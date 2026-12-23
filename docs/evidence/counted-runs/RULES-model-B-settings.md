# Sampling settings for model B, NVIDIA Nemotron 3.5 Bolt E4B (beside the frozen batch rules v6)

> Names of people and of our own agents are replaced by roles in [brackets], and references to our internal messages, files and commits are removed. Nothing else was changed.

Written down 2026-12-23 14:17Z, before any counted run of model B. A first practice run with LM Studio's own defaults had been started; its result was not known yet.

**Values:** temperature 1.0, top-k 64, top-p 0.95, min-p off, repeat penalty off, no presence penalty.

**Reason, the same for both models:** each model runs with its maker's own published values. Qwen had them through LM Studio's model.yaml (temperature 1.0, top-k 20, top-p 0.95,
repeat penalty off, presence penalty 1.5; its min-p: not measured yet, see below). For Bolt there is no such file on this PC. The rules allow sampling settings to differ per model, and differences are listed.

**Where they come from**
- Temperature 1.0 and top-p 0.95: NVIDIA's model card, "Recommended Sampling: Temperature 1.0, top_p 0.95 in both thinking modes",
  https://huggingface.co/nvidia/NVIDIA-Nemotron-3.5-Bolt-E4B-4GB (read today, revision f42033d1f1cbbb6c01610ee05d33644e7a611f49).
- Top-k 64: in the header of the model file NVIDIA published (general.sampling.top_k; temp 1.0 and top_p 0.95 stand there too).
- Min-p, repeat penalty and presence penalty: our reading. NVIDIA recommends none of them, so they are off.

**What LM Studio did without this:** for a request that names nothing it used its general defaults: temperature 0.8, top-p 0.95, min-p 0.05, repeat penalty 1.1 (measured by comparing
texts at the same seed; top-k could not be told apart in that test).

**How they are set:** as this model's default inside LM Studio. Nothing is put into the request, and the test setup stays as it is. It counts only if the same-seed test shows
that a request which names nothing really gets these values, also after the model is loaded again. If not, B runs with LM Studio's defaults and the write-up says so.
Context 32768 and one request at a time, as for Qwen.

Added 2026-12-23 14:32Z, before the first counted run:
- **Proof done:** model-B-nemotron/model-B-sampling-proof.txt. A request that names nothing gives the same text as one that names these values, also after loading the model again.
- **Qwen's min-p is not measured yet.** Its model.yaml has it switched off, but for Bolt the same kind of entry still gave min-p 0.05, until the value 0 was set explicitly.
  We measure it for Qwen after model B's runs. The first version of this note said "min-p off" for Qwen; that was not checked.
- **The request itself:** nothing recorded B's request in its practice runs, so its settings file says null there. We take it to be the same as Qwen's, because the same script
  writes the same setup, and only the model id differs.

Added 2026-12-23 15:49Z, after batch B: **Qwen's min-p is measured now: 0.05, not off** (model-A-qwen/model-A-sampling-check.txt). Its other values are its maker's. Bolt ran with
min-p 0. One seed of 16 tells 0 and 0.05 apart for Qwen, so the evidence is thin but points one way.
