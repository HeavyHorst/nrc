// Atomic transaction helpers. This module intentionally does not update the
// asset/edge caches: the transaction result identifies committed entities but
// does not contain their complete broadcast representation.

const { TransactionOpcode, TransactionOperation, TRANSACTION_FAILED_NONE } = window.NRCTransactionRequests;
const pendingTransactionRpc = new Map();
function settleTransaction(correlationId, ok, detail) {
  const pending = pendingTransactionRpc.get(correlationId);
  if (!pending) return null;
  pendingTransactionRpc.delete(correlationId);
  const callback = ok ? pending.onSuccess : pending.onError;
  if (typeof callback === "function") {
    try {
      callback(detail, pending);
    } catch (error) {
      console.error("[transactions] Pending request callback failed", error);
    }
  }
  return pending;
}

function sendCreateLinkedAsset(convId, assetType, preview, payload, companyId, options = null) {
  if (!ws || ws.readyState !== WebSocket.OPEN) return;
  if (!window.NRCAssets || typeof window.NRCAssets.generateCorrelationId !== "function") {
    throw new Error("NRCAssets.generateCorrelationId is unavailable");
  }

  const prepared = window.NRCTransactionRequests.prepareLinkedAsset(assetType, preview, payload, companyId);
  const correlationId = window.NRCAssets.generateCorrelationId();
  const packet = window.NRCTransactionRequests.createLinkedAsset(prepared, correlationId);
  const buffer = window.NRCDBRetry.operation(packet, options);

  const requestOptions = options && typeof options === "object" ? options : null;
  pendingTransactionRpc.set(correlationId, {
    convId: 0n,
    companyId: prepared.companyIdValue,
    assetType,
    onSuccess: requestOptions?.onSuccess,
    onError: requestOptions?.onError,
    context: requestOptions?.context,
  });
  sendPacket(buffer, correlationId);
  return correlationId;
}

// Task and slice membership commit together; a missing target leaves no orphan task.
function sendCreateSliceTask(title, description, sliceId, options = {}) {
  if (!ws || ws.readyState !== WebSocket.OPEN) return;
  const prepared = window.NRCTransactionRequests.prepareSliceTask(title, description, sliceId);
  const correlationId = window.NRCAssets.generateCorrelationId();
  const packet = window.NRCTransactionRequests.createSliceTask(prepared, correlationId);
  const buffer = window.NRCDBRetry.operation(packet, options);
  pendingTransactionRpc.set(correlationId, { kind: "slice_task", ...options });
  sendPacket(buffer, correlationId);
  return correlationId;
}

function sendAssetMetadataPatch(asset, preview, payload, options = {}) {
  if (!ws || ws.readyState !== WebSocket.OPEN) return;
  const prepared = window.NRCTransactionRequests.prepareAssetPatch(preview, payload);
  const correlationId = window.NRCAssets.generateCorrelationId();
  const packet = window.NRCTransactionRequests.assetMetadataPatch(asset, prepared, correlationId);
  const buffer = window.NRCDBRetry.operation(packet, options);
  pendingTransactionRpc.set(correlationId, { kind: "asset_patch", onSuccess: options.onSuccess, onError: options.onError });
  sendPacket(buffer, correlationId);
  return correlationId;
}

function sendGuardedDelete(type, id, updatedAt, options = {}) {
  if (!ws || ws.readyState !== WebSocket.OPEN) return;
  const correlationId = window.NRCAssets.generateCorrelationId();
  const packet = window.NRCTransactionRequests.guardedDelete(type, id, updatedAt, correlationId);
  const buffer = window.NRCDBRetry.operation(packet, options);
  pendingTransactionRpc.set(correlationId, {
    kind: "delete", type, id, onSuccess: options.onSuccess, onError: options.onError,
  });
  sendPacket(buffer, correlationId);
  return correlationId;
}

// Take scalar values before opening the dialog: broadcasts may replace the
// selected record, or mutate a cached object while the question is visible.
async function confirmGuardedDelete(type, id, updatedAt, title, onSuccess) {
  const label = type === TransactionOperation.TaskDelete ? "Task" : "Note";
  const socket = ws;
  const confirmed = await window.NRCDialog.confirm(
    `Delete ${label.toLowerCase()} #${id} “${title || "(untitled)"}”?`,
    { title: `DELETE ${label.toUpperCase()}`, confirmLabel: `Delete ${label}` },
  );
  if (!confirmed) return true;
  const onError = detail => showToast(`${label} #${id}: ${detail.failedOperation !== undefined
    ? "Delete rejected. Refresh and review the record before retrying." : detail.message}`);
  try {
    if (socket !== ws || !sendGuardedDelete(type, id, updatedAt, { onSuccess, onError })) {
      onError({ message: "Delete not sent. Check the connection and refresh." });
    }
  } catch (error) {
    onError(error);
  }
  return true;
}

function handleTransactionApplied(dataView) {
  let result;
  try {
    result = window.NRCFrames.decodeTransactionResult(dataView);
  } catch {
    return false;
  }
  const { status, correlationId, failedOperation, operations } = result;
  const count = operations.length;

  if (status === 1) {
    if (count !== 0) return false;
    settleTransaction(correlationId, false, {
      correlationId,
      failedOperation,
      message: failedOperation === TRANSACTION_FAILED_NONE
        ? "Transaction rejected"
        : `Transaction rejected at operation ${failedOperation}`,
    });
    return true;
  }
  if (failedOperation !== TRANSACTION_FAILED_NONE) return false;
  const pending = pendingTransactionRpc.get(correlationId);
  if (pending?.kind === "delete") {
    if (count !== 1 || operations[0].type !== pending.type || operations[0].entityId !== pending.id) return false;
    settleTransaction(correlationId, true, { correlationId, entityId: pending.id });
    return true;
  }
  if (pendingTransactionRpc.get(correlationId)?.kind === "asset_patch") {
    if (count !== 1 || operations[0].type !== TransactionOperation.AssetPatch) return false;
    settleTransaction(correlationId, true, { correlationId, assetId: operations[0].entityId });
    return true;
  }
  if (count !== 2) return false;

  if (pendingTransactionRpc.get(correlationId)?.kind === "slice_task") {
    if (operations[0].type !== TransactionOperation.TaskCreate ||
        operations[1].type !== TransactionOperation.EdgeCreate) return false;
    settleTransaction(correlationId, true, { correlationId, taskId: operations[0].entityId, edgeId: operations[1].entityId });
    return true;
  }
  if (operations[0].type !== TransactionOperation.AssetCreate ||
      operations[1].type !== TransactionOperation.EdgeCreate) return false;
  settleTransaction(correlationId, true, {
    correlationId,
    assetId: operations[0].entityId,
    edgeId: operations[1].entityId,
  });
  return true;
}

function handleTransactionErrorResponse(originOpcode, correlationId, message = "") {
  if (originOpcode !== TransactionOpcode.Apply) return false;
  settleTransaction(correlationId, false, {
    correlationId,
    originOpcode,
    message: (message || "Unknown server error").trim(),
  });
  return true;
}

function clearPendingTransactionRpc() {
  for (const correlationId of [...pendingTransactionRpc.keys()]) {
    settleTransaction(correlationId, false, {
      correlationId,
      uncertain: true,
      message: "Connection lost. Transaction outcome is unknown; refresh before retrying.",
    });
  }
}

window.NRCTransactions = {
  sendCreateLinkedAsset,
  sendCreateSliceTask,
  sendAssetMetadataPatch,
  sendGuardedDelete,
  confirmGuardedDelete,
  handleTransactionApplied,
  handleTransactionErrorResponse,
  clearPendingTransactionRpc,
};
