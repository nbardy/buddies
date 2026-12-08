# The owner's goal

I want one engine that does forces, moving bodies and wind at the same time. Today no engine
does. Engine E (the Eulerian CUDA solver) is the one I want to carry all three; Engine A (CUDA
APIC) is measured on the same cases so the matrix shows where each stands.

The rows are the ones already written down in `goals/2026-10-12_three_engine_goals.md`, unchanged:

- **R6 forces.** Foil lift within 10% at Re 1000 on two grids, with the error falling.
- **R7 moving bodies.** Floating-box draft within 2%, heave decays, period within 5%; a dropped
  rock settles; momentum exchange closes.
- **R9 wind.** Solved air/water coupling, not only a prescribed stress; setup slope within 10% of
  τ/(ρgh).

R12 conservation is checked inside each of those cases. Sand (R8) is out of scope here.

Where it stood on 2026-10-12: Engine E has foil lift 15.75% low, draft off by 16.5%, wind setup
31% low. Engine A has a sphere force 177% high and nothing else measured on CUDA.

What went wrong before is the reason for the rules. Plate lift took about nineteen paid attempts,
each one moving the fault to the next particle. The beta quietly depended on the hardest physics
row. So: each row gets a written diagnosis of the whole failure class first, a free local replay
of its saved failures before any paid run, and at most two paid tries. The rows are independent
of each other and can be worked at the same time. Inside a row the work is serial.

Done means all three rows pass their frozen gates on Engine E, from one committed source, with
the cost recorded, re-scored by the host and not by the people who fixed it. If a row does not
close in two strikes, I want the matrix to say so plainly and the failure-class document to tell
me what decision I have to make.
