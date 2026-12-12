//
//  BeaverTools.swift
//  Beaver
//
//  Every tool the MCP server offers. A user-facing capability added to
//  Beaver gets its tool here (see CLAUDE.md → MCP), and a row in
//  Beaver/Resources/MCP.md; MCPDocDriftTests keeps the two equal.

public enum BeaverTools {
    public static var all: [MCPTool] {
        let groups: [[MCPTool]] = [
            StatusTools.all, SessionTools.all, LogTools.all, IssueTools.all, NetworkTools.all, StorageTools.all,
            StateTools.all, CommandTools.all, ToolboxTools.all, WatchTools.all, JournalTools.all, UITools.all,
            SchemeTools.all, InfoTools.all, RemoteTools.all,
        ]
        return groups.flatMap { $0 } + [GuideTool.tool]
    }
}
