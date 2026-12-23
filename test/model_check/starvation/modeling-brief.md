# Can an old callback wait forever while the worker stays busy?

Keep the ordinary callback queue nonempty across worker turns. Track the
previous wave's outstanding send separately from new sends. Check whether
ready SQLite results get service even when no tick polls the eventfd.

Replay 16 saturated Linux turns and one cleanup turn. Then remove the turn
counter and cleanup from the model. Check infinite cycles under weak fairness
of the worker as a whole, without assuming fairness of either service class.
