# Retained messages across restarts

Does the history after a restart explain the acknowledgements a sender saw?
Can a retry create a second record? The [retained DM contract](../../../docs/DEVELOPMENT.md#retained-dms)
separates membership from message retention. Leaving changes membership, while
reopening the same pair restores the unexpired history.

The [Go probe](../../e2e/retained_model_test.go) drives real WebSockets against
an isolated server per case. Each starts with one worker and restarts with two.
The [runner](../../run_retained_model.py) inserts two process exits into the
frozen copy of `retained_message_handlers.odin`. Neither exit runs shutdown.

| Case | Boundary | Observable contract |
|---|---|---|
| 1 | Exit 81 before the WAL append | Empty first page, one message after retry |
| 2 | Exit 82 after successful fsync completion, before releasing waiting outboxes | No ACK received, original sequence on retry |
| 3 | Delay processing the successful fsync callback for 250 ms, then kill after the sender reads the ACK | The sender observes the ACK only after the worker applies the sync result. Original body and sequence survive. |
| 4 | Hold the first staged append until a second socket submits the same ID. Retry from two sockets after restart. | All four ACKs identify the same row and timestamp. |
| 5 | Pin a read during rotation, restart, retry message 1 and write message 5. Run retention during a second read. | Both operations wait for the reader. The second read sees five messages. Only message 5 survives cleanup and both restarts. |
| 6 | Pause Bob's admitted send until Alice leaves. | Bob's append completes after the membership change. |
| 7 | Wait for Bob's ACK before Alice leaves. | Both messages precede the membership change. |
| 8 | Pause a send from Alice's third device until she leaves. | The admitted send completes. A new send on that device fails. |

In all DM cases Alice's second device has an outstanding history request when
she leaves. The probe checks that the server rejects that reply and further
reads, sends and subscriptions on all her devices. After restart only Bob still
lists the pair. Alice reopens it with Bob offline and sees both messages.

All room cases also submit a different body under the first ID. The server must
return the correlated conflict and preserve the original history. A separate
subscriber expects one broadcast for the fresh write in case 1 and none for
replays in cases 2–5, up to its correlated history response. The probe
checks sender, content, conversation and full client ID before projecting each
page to sequence/ID pairs. The model starts with an empty shard. No other
conversation allocates sequence numbers in it.
