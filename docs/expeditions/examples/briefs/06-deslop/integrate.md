# Integrate: one commit per wave

Integrate this wave's supplied slice commits in order onto your starting checkout. Keep each
retirement and every fix-guard. Resolve only integration conflicts; stop if a new behavior
decision is needed. Do not push or merge main. Produce one commit containing the target and all
prior waves. Run the complete repo checks on the integrated commit and report each unmerged slice
with its reason.
