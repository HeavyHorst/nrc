# Observe the worker turn and the actual poll set

Reuse the budget fixture and take the turn body directly from `worker_thread`
in a disposable snapshot. Record both drain boundaries, the kernel readiness
bits and the remaining descriptor state at tick return. Inject a socket byte
after the initial flush for simultaneous and ring-only readiness. For the
backlog, retire real send CQEs before dispatching callbacks. Verify every send
once and check the receive byte. Use no sleep to establish readiness.
