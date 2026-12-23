# A saturated port starts with 63 requests

At `8f0e557` each Linux trace started with 48 writes and 15 reads. NRC charged
15,783,198 of 16,777,216 bytes. The remaining 994,018 bytes could not cover
another read's 1 MiB result allowance. The writer already held all 48 write
slots. Neither rejection consumed an ID or an outstanding credit.

| Total callbacks | Callbacks per wave | Ready work after each nonfinal wave | TLC states |
|---:|---|---|---:|
| 63 | 63 | None | 177 |
| 64 | 64 | None | 486 |
| 65 | 64, 1 | One writer result in the ring | 797 |
| 129 | 64, 64, 1 | First 61 on the list and one in the reader ring, then one on the list alone | 20,696 |

Callback two can replace the first released request. In the 65-result case,
callback 64 submits the last write after the worker has scanned both rings.
In the 129-result case, callbacks 2 through 67 each submit a replacement.
The descriptor stayed readable at all three nonfinal boundaries. After the
last wave each port had zero credits, no pending callbacks and a quiet fd.
