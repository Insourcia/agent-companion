// Package version holds the node's version and that of its peer-to-peer protocol.
package version

// Node is set at build time with -ldflags "-X agentcompanion/node/internal/version.Node=x.y.z",
// the app version: the node ships and updates with the app.
var Node = "0.1.0-dev"

// Protocol is the major version of the node-to-node protocol.
const Protocol = 1
