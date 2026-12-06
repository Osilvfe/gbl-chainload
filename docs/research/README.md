# Reverse engineering and research

| Document | Scope |
| --- | --- |
| [findings.md](findings.md) | Consolidated boot-chain, patch and device observations |
| [fbe-set-seed-investigation.md](fbe-set-seed-investigation.md) | KeyMaster FBE_SET_SEED investigation |
| [vbmeta-graft-vs-construct.md](vbmeta-graft-vs-construct.md) | AVB metadata grafting versus constructing new metadata |
| [dsu-mode2-avb.md](dsu-mode2-avb.md) | DSU first-stage AVB failures, mode-2 state separation and opt-in patch11 |
| [recovery-installer.md](recovery-installer.md) | Recovery installer design rationale and portability research |

Findings may refer to dated firmware versions, experiments or older tool
names. Preserve those qualifications; a patch match is not proof of device
compatibility. Use the root README for current commands.

Dated verification records live in [archive/validation/](../archive/validation/).
Private captures stay in ignored `logs/` or `local/`, not in this directory.
