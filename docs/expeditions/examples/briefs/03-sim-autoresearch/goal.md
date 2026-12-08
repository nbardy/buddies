# The owner's goal

Make the WebGPU APIC engine (`prototypes/surf_engine_v1`) faster without making it less accurate,
and do it as a search I do not have to babysit.

I want many ideas tried in parallel: kernel variants, solver changes, precision, scheduling. Each
one has to clear the same matched-error gate before its speed counts for anything. Use the local
M4 for a quick screen and Modal for the full case set, and keep the implementers working while the
GPU is busy.

Two things have burned us before. First, noisy baselines: we once recorded a false 0.842× because
the A and B runs were not paired. If the benchmark cannot tell an A/A pair apart from a real
change, fix the benchmark before tuning anything. Second, repetition: the swarm re-tested ideas
that were already in the graveyard, and wrote hundreds of notes while no kernel moved. Keep one
dense shared record of what was tried and what it measured, and make every proposer read it.

A real result is one candidate that is at least 15% faster at matched error on the frozen cases,
under complete cost, on a named L4, confirmed by an ABBA audit and checked by someone who did not
build it. "Nothing beat the baseline, and here are the twelve ideas that failed and why" is also
a result I will accept. Either way the graveyard in `KEY_LEARNINGS.md` gets the new rows.
