# The owner's goal

The September lean rewrite cut this repo from 133,955 lines to 99,841 and made it much faster, but
it missed its own 3–4× target, and the same facts are still defined in more than one place. I want
the next cut done properly: one canonical owner for each fact in the data model, every superseded
path deleted along with its tests, and the types unified so the compiler carries the distinctions
instead of `if` ladders and optional fields.

Measure before anything is changed. Then write the lean target with line budgets and a named owner
per fact, and cut toward it in waves of small, file-fenced slices that each pass the real checks on
their own commit. I do not want another large branch that verifies green against a dirty tree.

Everything I use must keep working: chats, Buddies, channels, expeditions, the mobile tree. Report
the net source delta with tests counted separately, the deletion list per slice, and anything you
chose to keep and why. If the 80,000-line bar turns out to be wrong, say so with the numbers; do
not hit it by moving code into places the count does not look.
