# Six traces cover 52 attempts

The fixture issues one burst, receives every admitted result and holds them
while it tests retries. Each row lists request IDs local to that run.

| Case | Connection limit | Worker limit | Unavailable | Stored task IDs |
|---|---|---|---|---|
| Slots | 3 | 6, 8, 9 | none | 1, 2, 4, 5, 10 |
| Bytes | 2 | 6, 8, 9 | none | 1, 3, 4, 5, 10 |
| Connection count | 5 | none | none | 1, 6 |
| Connection bytes | 2 | 6 | none | 1, 5 |
| Stream pressure | none | 3, 4, 5 | 7 | 1, 6 |
| Reader borrowing | none | 6 | none | 1, 7 |

The 36 admitted jobs produced 37 publications, receipts and returns apiece
across the suite. The extra result belongs to the two-chunk stream. Attempt 4
follows the first return. Attempt 5 follows receipt of the last chunk. Only
attempt 6, after the last return, can use the writer slot.
