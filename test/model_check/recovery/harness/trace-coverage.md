# All five streams accepted a follow-up read

The original receive delivered one terminal callback in each Linux run.
The follow-up used the same socket after the pool balance reached zero.

| Scenario | Kernel ENOBUFS | Retries | Target callback | TLC states |
|---|---:|---:|---|---:|
| Free a buffer before retry | 1 | 1 | Original byte | 35 |
| Cancel with an error waiting | 1 | 0 | Error | 45 |
| Cancel with retry data waiting | 1 | 1 | Original byte | 55 |
| Cancel a pending read | 0 | 0 | Error | 21 |
| Reoccupy the first free buffer | 2 | 2 | Original byte | 49 |

With an error waiting, the follow-up read recovered the original byte without
another write. The target stayed allocated until cancel dispatch. With a
pending read, the cancel acknowledgement ran first and the target stayed
allocated until the error callback. All final queue and pool counts were zero.
