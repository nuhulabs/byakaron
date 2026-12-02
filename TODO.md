# To do

## Measure autocorrect before tuning it

The composer's autocorrect (src/Composer/Decoder.zig) uses cutoffs measured
only for key slips (`zig build e2e -- key-slips`, src/KeySlipEval.zig). The
spelling variants (src/Composer/Phonetic.zig), missing-space splits, the
personal model (src/Composer/Model.zig), context, previous-word fixes and the
English loanwords are not measured yet. Grow KeySlipEval into a typing
simulator:

- Take corpus sentences, type them back as Banglish with the variants people
  use (Phonetic.zig's rules run the other way, dropped spaces, English
  loanwords), and sample each tap from a Gaussian round its key's centre.
- Type them through a real `Composer`, with and without Byakaron.db (iOS and
  the web have none), with an empty and a trained typing model.
- Report, per setting and per kind of evidence:
  - word error rate after correction;
  - **false corrections**: correctly typed words (names, rare words, English)
    Space changed. This is the number that decides whether autocorrect feels
    right; keep it at or below what Avro alone does;
  - keystrokes saved by completions and next-word predictions.
- Tune `Decoder`'s weights, `Composer.autocorrect_milli_*`, the split and
  spelling costs and the rare-word surcharges against it.
