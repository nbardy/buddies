# Mine: what practitioners say in public

Your brief names the venue: its `id`, `where` to search, and what the complaints are `about`.
Below, `<id>` means that venue's `id`.

The vendor pages told us what companies say about themselves. They did not tell us what the
people who buy, build or do this work complain about. That is what you are looking for, in their
own words.

## Search

- Only posts dated after 2024-11-08. Count older ones separately as OLD and do not quote them as
  current.
- Public pages only. If a thread needs a login, record it as `login-blocked` and move on.
- For each query you run, write the query and how many result pages you read.
- Stop a query when two result pages in a row add no new eligible thread, or at 50 threads.

## Record

In `sources/<id>.md`, one row per thread: URL, date, retrieval date, status.

For every complaint or stated workaround you keep, write the exact quoted words, the URL, and one
of these tags for the speaker:

- `first-person`: they describe their own work or purchase.
- `promotional`: they sell something in the thread.
- `inferred`: you are guessing who they are. Say what you are guessing from.

A script checks that each quote appears in the stored page. A paraphrase written as a quote fails.

## Do not

- Count the same complaint twice when it is cross-posted. Match on URL and near-identical text.
- Treat a vendor employee's post as a buyer's.
- Summarize sentiment. We need the cases, not a mood.

## Report

Say how many threads you read, how many complaints you kept, and how many of those are
first-person. If this venue has almost nothing, say so: a quiet venue is a finding.
