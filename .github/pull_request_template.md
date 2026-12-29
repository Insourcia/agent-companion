## What changes for the user


## How I checked it

- [ ] `swift test` passes
- [ ] `go test ./...` passes in `node/` (if the peer-to-peer node changed)
- [ ] `go test ./...` passes in `server/agco-relay` (if the relay changed)
- [ ] `go test ./...` passes in `server/agco-comptes` (if the team space server changed)
- [ ] `gofmt -l .` prints nothing in each Go module that changed
- [ ] `python3 -I scripts/l10n-keys.py` reports no missing translation (if interface strings changed)
- [ ] Screenshots in both light and dark themes (if the interface changed)

## Notes for the reviewer

