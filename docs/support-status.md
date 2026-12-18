# What is stable, experimental, or unmaintained

- **Stable** means you can expect the public contract to hold.
- **Experimental** means the API and behaviour may change in a minor release.
- **Unmaintained** means the material is kept for reference. CI skips it and
  you should not expect it to work from the current checkout.

For individual modules, follow the API reference groups **Stable center** and
**Experimental optimizers and advanced workflows**. **Extension interfaces**
lists callbacks for implementers. These groups come from `priv/public_api.json`,
which follows `priv/public_api_policy.json`. The labels below apply to public
contracts only. For examples and research, they describe the workflows shown.

## Coverage by area

`mix check` checks formatting, compiles with warnings as errors and runs the
ordinary test suite. The table calls this **Check**. Other names are separate
Mix tasks in repository CI. On `main` and tags, `differential.check` compares
selected behaviour with a pinned upstream DSPy version and `package.check`
verifies the Hex package.

| Area | Status | What it covers | What CI runs |
| --- | --- | --- | --- |
| Facade and core values | Stable | Program calls, signatures, examples, predictions, tools and settings | Check |
| Core prediction in `lib/imp/predict/` and `lib/imp/predict.ex` | Stable | `Imp.Predict`, `Imp.Predict.ChainOfThought` and `Imp.Predict.ReActV2` | Check |
| Extra strategies in `lib/imp/predict/` | Experimental | RLM, CodeAct, ProgramOfThought, BestOfN, Refine, Parallel, KNN, RAG and the older ReAct | Check |
| `lib/imp/adapter/` | Stable | Render requests and parse model responses | Check |
| Evaluation, metrics and confidence | Stable | Score predictions and estimate confidence | Check and `differential.check` for metrics |
| `lib/imp/experiment/` | Stable | Select a program and evaluate it on held-out data | Check |
| Prompt optimizers in `lib/imp/optimizer/` | Stable | GEPA, MIPROv2, SIMBA, COPRO, InferRules, BootstrapFewShot with or without random search, LabeledFewShot, KNNFewShot, Ensemble and saved results in Artifact | Check and `differential.check` |
| Weight training and newer optimizers in `lib/imp/optimizer/` | Experimental | GRPO, BootstrapFinetune, BetterTogether, Avatar, SignatureOptimizer and Playbook | Check |
| `lib/imp/optimize/` | Experimental | Optimize Anything searches over arbitrary candidates | Check |
| `lib/imp/training/` | Experimental | Chat datasets and Fast-Slow training | Check and `protocol.check` |
| Provider client in `lib/imp/clients/` | Stable | Send model requests through ReqLLM | Check |
| Training and batch clients in `lib/imp/clients/` | Experimental | Submit jobs, track training and deploy trained models | Check and `protocol.check` |
| MCP and ACP entry points | Stable | Import MCP tools and expose a program through ACP | Check for both and `protocol.check` for MCP |
| Other MCP and ACP support modules | Experimental | Protocol helpers beyond the stable tool kinds, imports, connections and call failures | Check for both and `protocol.check` for MCP |
| Runs and supervision | Experimental | Start, observe and cancel supervised runs | Check |
| `lib/imp/tracking/` | Experimental | Record sessions in MLflow or Weights & Biases | Check |
| `lib/imp/playbook/` | Experimental | Collect and revise guidance for future calls | Check |
| `bench/` | Experimental | Local benchmark tools excluded from Hex | Check compiles and unit-tests the tools |
| `benchmarks/` | Experimental | Benchmark datasets and configurations | Check validates `benchmarks/authorities.json`. Most datasets and configurations are skipped on pull requests. |
| `research/` | Experimental | Most experiments need a provider key or local model | Check runs two provider-free checks |
| `docs/` | Stable | Published guides and reference pages | Check tests documentation contracts and `docs.check` renders ExDoc |
| `livebooks/` | Stable | Runnable tutorials | `docs.check` and `livebook.execute.check` |
| `examples/deployment/` | Stable | Run a program in an OTP application | Check tests workflows and `package.check` verifies shipped files |

## Unmaintained

No top-level library directory is unmaintained. Two exceptions to the
research and benchmark rows above cannot run from this checkout.

- **Unmaintained** — `research/matched_instruction_family_ifbench/` imports a
  module on the DSPy side that is no longer in the repository.
- **Unmaintained** — `benchmarks/data/gepa-campaign-full/` lacks the dataset
  split files listed in its manifest.

For help building a program, see [Modules and composition](diving-deeper/modules-and-composition.md),
[Choosing an optimizer](diving-deeper/choosing-an-optimizer.md) and
[Production](production.md).
