# OSWorld and Rick

Researched 2026-11-04 from the OSWorld and macOSWorld repositories and the OSWorld-Verified post. Items marked "unverified" were not confirmed from a primary page and need a check before anyone relies on them.

Short answer: OSWorld-Verified cannot score Rick as shipped, because it tests agents inside Ubuntu (and Windows) virtual machines and Rick drives the Mac it runs on. The closest public benchmark for a macOS agent is macOSWorld. It is feasible but costs real money and about one to two weeks. Neither is implemented here.

```
 OSWorld-Verified            macOSWorld
 ----------------            ----------
 guest: Ubuntu VM            guest: macOS (AWS Mac instance, or community VMware)
 agent: predict(obs)->code   agent: Python file in agent/, step loop
 Rick fit: poor              Rick fit: possible, needs a driver
```

## What OSWorld-Verified is

- Open-ended computer tasks scored by scripts that inspect the VM afterward. 369 tasks in the original set. Eight depend on Google Drive and can be excluded, leaving 361, which the maintainers accept for leaderboard submission.
- OSWorld-Verified (announced 2025-07-28) fixed about 300 reported problems, mostly in evaluators, and moved the infrastructure to Docker, then AWS, with up to 50 parallel environments. A full AWS run takes about an hour.
- Environment providers: VMware (Workstation or Fusion), VirtualBox, Docker with KVM, AWS, Modal, Daytona. Guest OS is Ubuntu, and Windows is partly supported. macOS hosts have no KVM, so on a Mac the documented path is VMware Fusion. VirtualBox on Apple silicon is warned against. The guest is never macOS.
- Tasks lean on live websites. The maintainers warn that sites change, CAPTCHAs and IP blocks break runs, and some tasks depend on live content.

## How a custom agent runs

1. Clone `xlang-ai/OSWorld`, install Python 3.10 or newer, set up a provider (VMware Fusion on a Mac).
2. Write an agent class with `reset()` and `predict(instruction, obs)`. It returns `(response, actions)`.
   - `obs` carries a screenshot (raw bytes), an accessibility tree string, both, or set-of-mark data.
   - Actions are `pyautogui` code strings or the `computer_13` enumerated actions.
3. Import it in `scripts/python/run_multienv.py` (parallel) or `run.py` (single, deprecated). Set a step cap. The example baselines use 15 steps.
4. Run. The harness resets the VM, calls `predict` per step, runs the actions in the guest, then runs the task's evaluator.

## Licensing

- OSWorld code: Apache-2.0 (stated on the repository page).
- The task data and the VM image contain third-party apps and website interactions. The Verified post states no separate data license. Read the repository `LICENSE` and the Hugging Face dataset card before redistributing task files. Publishing scores and the setup report is not restricted by anything found.
- macOSWorld: the repository links a `LICENSE` file but the license was not readable during this research (unverified). Check it before use.
- Apple's macOS license allows at most two additional macOS VMs on Apple-branded hardware (unverified here, from the Apple software license agreement). That limits local parallelism for any macOS guest.

## Verified leaderboard rules

- A "Verified" score is reported by the maintainers: you schedule a meeting, they run your agent code on their side, and you allow them to disclose the agent implementation. The model API can stay private. You provide a report on the setup. Trusted institutions can share trajectories and monitoring data instead.
- Self-reported numbers are allowed in your own materials but must not be called OSWorld-Verified. Say "OSWorld, our run, N steps, date, commit", and list changes to the task set.
- Third-party boards mix step caps, images and tool permissions. Do not compare a number to them without matching those.

## Why Rick does not fit OSWorld directly

| Need | OSWorld | Rick today |
| --- | --- | --- |
| Where the agent acts | Ubuntu guest, via `pyautogui` strings | The Mac it runs on, via accessibility and app tools |
| Agent API | `predict(obs)` returns code | `rick chat --stream-json`, prompt in, events out |
| Observation | Screenshot or a11y tree supplied each step | Rick takes its own observations |
| Tasks | LibreOffice, Chrome, GIMP, VS Code on Linux | Calendar, Reminders, Files, Mail, Safari on macOS |

Wrapping Rick's model in a `predict()` class would measure the model with a thin prompt, not Rick. Pointing Rick at a Linux VM would need a remote-desktop driver Rick does not have. Neither result supports a claim about Rick.

## Options

### A. macOSWorld (recommended if any public benchmark is wanted)

- 202 interactive tasks over 30 apps, 28 macOS-exclusive, in English, Chinese, Arabic, Japanese and Russian, plus an English safety set for deception attacks. Task folders cover system apps, system and interface, productivity, media, file management, advanced, multi-app and safety.
- Official setup: a local Python testbench connects over SSH and VNC to an AWS EC2 Mac instance. Each task takes roughly 15 to 20 minutes, mostly snapshot recovery. There is a community VMware variant (`yangpei-comp/macosworld_vmware`) that runs locally.
- Agents are Python files in `agent/`, registered in `agent/get_gui_agent.py`, with a `--max-steps` flag. The observation and action formats are screenshot and GUI actions, so the same gap applies: Rick would need a driver that sends the task text to Rick and lets Rick act on the guest Mac.
- Effort, rough:
  - 1 to 2 days: run a built-in baseline agent to confirm the harness works.
  - 2 to 5 days: a driver where Rick runs inside the guest macOS and receives the task text. That needs a signed Rick.app in the guest, permissions pre-granted in the snapshot, and the `rick chat` CLI called over SSH. The step budget comes from Rick's own `--budget`.
  - 1 to 3 days: runs, plus manual review of failures, since evaluators can be wrong.
  - Cost: EC2 Mac dedicated hosts have a 24 hour minimum allocation (unverified here), plus model API spend.
- Feasibility: medium. Real, but the result is "Rick inside macOSWorld's VM image", not Rick on a user's Mac, and a number that is not comparable to the paper's agents unless step caps and models match.

### B. OSWorld-Verified (not recommended for a macOS agent)

- Only meaningful as a model comparison with a `predict()` shim. Effort about 3 to 5 days with VMware Fusion on Apple silicon (ARM Ubuntu image support should be confirmed first, unverified). Result: does not say whether Rick works on a Mac.
- Feasibility for Rick the product: low.

### C. Keep `evals/` as the primary evidence

- `tasks.json` and `siri_tasks.json` run through the real `rick` CLI on a real Mac, with approvals counted. They are small and written by the Rick team, so they prove regressions and safety, not general ability. Say that wherever the numbers are quoted.

## Small adapter path

There is no small adapter. The only cheap piece is a results converter: a script that reads macOSWorld or OSWorld result JSON and writes records in `evals/` format, so `score.py` can print one summary. Do that only after a macOSWorld run exists.

## Sources

- https://github.com/xlang-ai/OSWorld (Apache-2.0, providers, run scripts, Verified submission)
- https://github.com/xlang-ai/OSWorld/blob/main/mm_agents/README.md (agent interface)
- https://xlang.ai/blog/osworld-verified (what changed, infrastructure, submission)
- https://github.com/showlab/macosworld and https://arxiv.org/abs/2506.04135 (macOSWorld)
