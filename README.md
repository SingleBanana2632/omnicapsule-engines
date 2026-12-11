# omnicapsule-engines

The central repo for the engines the OmniCapsule launcher installs. It keeps our forks synced with their
upstreams, moves version pins, mirrors download-only engines and hosts the registry.

## Registry
The launcher reads `engines_registry.json` from `main`:
`https://raw.githubusercontent.com/SingleBanana2632/omnicapsule-engines/main/engines_registry.json`

## Workflows
- `sync.yml` (`scripts/sync.sh`, twice daily and on demand): fast-forwards each fork's `main` to upstream, merges
  it into `omnicapsule`, waits for the fork's release build and writes the new `build-…` tag into the registry.
  When upstream has not moved it still ships our own fork commits: it pins the newest release of a self-building
  fork, and starts the 3DS bundle build when `omnicapsule-3dsrecomp`'s head differs from the sha at the end of the
  pinned `build-<zakuro>-<3dsrecomp>` tag. It also pins every other release source (eidos, the Switch recomps,
  `mirror-*`) to the newest release that passes its `tag_filter` and ships every asset, the release the app picks.
  It runs `mirror.sh` itself between pinning upstream and `mirror-*` sources, since its own pushes start no workflows.
  A manual run with `dry_run` only prints what it would do.
- `mirror.yml` (`scripts/mirror.sh`, on registry changes, weekly and on demand): copies the pinned upstream release
  assets of download-only engines, unmodified and with the upstream license, into `mirror-<engine>-<tag>` releases
  here. Engines whose upstream has no license file are skipped.

## Forks (`forks.tsv`)
| Fork | Upstream | Engine | Built by |
|---|---|---|---|
| `omnicapsule-gen4recomp` | `sohamb117/gen4recomp` | gen4recomp | itself |
| `omnicapsule-zakuro` | `fearkov/zakuro` | 3dsrecomp-zakuro | itself |
| `omnicapsule-3dsrecomp` | `fearkov/3dsrecomp` | 3dsrecomp-zakuro | `omnicapsule-zakuro` |

`keep_workflows` lists the workflow files allowed to stay active in a fork. The sync disables any other active
workflow, and does not push a merge that adds a new one until it is listed in `keep_workflows` (it may run) or
`drop_workflows` (pushed, then disabled).

## "Engine sync:" issues
Each problem opens one issue; a repeat adds a comment with the run link. Closing one as *not planned* keeps it quiet
apart from comments.
- **upstream rewrote history:** fork `main` could not fast-forward. Compare upstream with our `main` and decide
  whether to reset it.
- **merge conflict:** merge upstream into `omnicapsule` by hand, fix, push.
- **license changed:** the merge touches `LICENSE*`. Read the change, then merge by hand if it is acceptable.
- **new upstream workflow / upstream workflow disabled:** review the file, then list it in `forks.tsv`.
- **build failed:** open the run link, fix on the fork's `omnicapsule` branch. The pin stays on the last good build
  and moves on the next sync once a fixed build succeeds, even if upstream has not moved.

## Rotating `SYNC_TOKEN`
Create a new fine-grained token (resource owner `SingleBanana2632`; repos `omnicapsule-gen4recomp`, `-zakuro`,
`-3dsrecomp`, `-engines`; Contents, Workflows, Issues, Actions: read and write; 1 year), then run
`gh secret set SYNC_TOKEN -R SingleBanana2632/omnicapsule-engines` and paste it at the prompt.
