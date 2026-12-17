public import VHCore

// JSONValue, JSONObject and Nullable live in VHCore (shared): the bridge's tools for this Mac's vaults speak JSON in the
// This Mac space, which never links VHContract (design/lite-node.md). The contract and its clients keep these names.
public typealias JSONValue = VHCore.JSONValue
public typealias JSONObject = VHCore.JSONObject
public typealias Nullable<Wrapped> = VHCore.Nullable<Wrapped>
