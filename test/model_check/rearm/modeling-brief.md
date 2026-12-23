# Can a notification outlive the result that caused it?

Keep one read and one write in flight on a single worker port. Give the
worker one result per turn, then refill that lane before rearming. Check
whether both lanes keep making progress across repeated turns, even when
a result returns before its publisher writes the eventfd. Stop refilling
and check that the worker can drain the last signal and sleep.

Use real Linux traces for finite prefixes. Explore a finite cyclic state
space under weak fairness of the three owners, successful I/O and ordered
atomic operations. Exclude weak memory, signal interruption, streaming,
shared ordering keys and the outer network scheduler.
