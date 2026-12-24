# GigaAM-v4 vs GigaAM-Multilingual-v2 on Russian speech (2026-12-24)

Official PyTorch weights, revision `rnnt`, CPU float32, same clips for both models. Multilingual ran with `language="ru"`.
v4 was NOT tested through the Core ML conversion used by the app. The run was stopped at 343 paired clips of 783 prepared.

| Set | Clips | WER v4, % | WER Multilingual, % | Difference, 95% interval |
| :-- | --: | --: | --: | :-- |
| Golos crowd (short commands) | 64 | 11.73 | 10.42 | -1.30 [-4.76, +2.33] |
| Golos farfield (distant mic) | 62 | 5.75 | 3.51 | -2.24 [-4.62, -0.31] |
| FLEURS (reading) | 64 | 3.84 | 3.59 | -0.25 [-1.10, +0.54] |
| Podlodka (IT podcast) | 17 | 5.51 | 5.99 | +0.48 [-0.57, +1.64] |
| RuDevices (live speech) | 60 | 11.63 | 12.56 | +0.93 [-0.70, +3.15] |
| Russian LibriSpeech | 60 | 4.15 | 4.53 | +0.39 [-0.73, +1.64] |
| **All real speech** | 327 | 5.92 | 5.84 | -0.08 [-0.68, +0.53] |
| Synthetic IT phrases (`say`, Milena) | 16 | 27.48 | 25.19 | -2.29 [-7.63, +4.44] |

Formatted (e2e) output, lowercase, punctuation ignored. Raw output on real speech: 4.88 vs 5.00.
Number and Latin/Cyrillic spelling differences count as errors, which inflates the IT set.
Peak memory footprint: v4 1.41 GB, Multilingual 3.52 GB. Weights: 486 MB vs 1575 MB. Parameters: 238M vs 776M.

Reproduce: put both `rnnt` revisions in /tmp/gigaam-cmp/models/{v4,multi} and the parquet test splits in /tmp/gigaam-cmp/data
(file names are in bench.py), then run `bench.py prepare`, `bench.py run v4 -`, `bench.py run multi ru`, `score.py`.

Model commits: `ai-sage/GigaAM-v4` 9fe3ebf50c9e0cce5eed60d546938632238b6a96, `ai-sage/GigaAM-Multilingual-v2` c21483b5e185ff32f6fb2e2c801f92f4e7fbfee8.

Test data: first test shard from the `refs/convert/parquet` branch of each Hugging Face dataset, saved as `<name>.parquet`:

| Name | Dataset |
| :-- | :-- |
| podlodka | bond005/podlodka_speech |
| farfield | bond005/sberdevices_golos_100h_farfield |
| rudevices | bond005/sova_rudevices |
| rulibri | bond005/rulibrispeech |
| crowd | bond005/sberdevices_golos_10h_crowd |
| fleurs | google/fleurs, config `ru_ru` |
