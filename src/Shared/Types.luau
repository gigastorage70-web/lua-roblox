--!strict

export type Result<T, E> =
    {
        ok: true,
        value: T,
    }
    | {
        ok: false,
        error: E,
    }

export type LogLevel = "DEBUG" | "INFO" | "WARN" | "ERROR"

export type LogEntry = {
    seq: number,
    timestamp: number,
    level: LogLevel,
    component: string,
    message: string,
    traceId: string?,
    fields: { [string]: any }?,
}

export type LogQuery = {
    minLevel: LogLevel?,
    component: string?,
    traceId: string?,
    limit: number?,
}

export type SchemaRule = {
    type: "string" | "number" | "boolean" | "table" | "array" | "any",
    optional: boolean?,
    nullable: boolean?,
    min: number?,
    max: number?,
    integer: boolean?,
    minLen: number?,
    maxLen: number?,
    pattern: string?,
    enum: { any }?,
    fields: { [string]: SchemaRule }?,
    allowUnknown: boolean?,
    maxKeys: number?,
    items: SchemaRule?,
    maxItems: number?,
    maxDepth: number?,
    predicate: ((value: any) -> (boolean, string?))?,
}

export type PlayerData = {
    schemaVersion: number,
    coins: number,
    level: number,
    xp: number,
    role: string,
    flags: { [string]: boolean },
    updatedAt: number,
}

export type StatePatch = {
    coins: number?,
    level: number?,
    xp: number?,
    role: string?,
    flags: { [string]: boolean }?,
}

export type StateSnapshot = {
    userId: number,
    data: PlayerData,
    dirty: boolean,
    revision: number,
    loadedAt: number,
    lastSavedAt: number?,
}

export type CommandContext = {
    invokerId: number,
    invokerName: string,
    invokerRole: string,
    invokerRank: number,
    dryRun: boolean,
    traceId: string,
}

export type CommandArgDef = {
    name: string,
    type: "string" | "number" | "integer" | "boolean" | "userId",
    required: boolean?,
    default: any?,
    description: string?,
}

export type CommandDef = {
    name: string,
    description: string,
    minRank: number,
    cooldownSec: number?,
    args: { CommandArgDef },
    handler: (ctx: CommandContext, args: { [string]: any }) -> (boolean, any),
}

export type CommandResult = {
    ok: boolean,
    command: string,
    dryRun: boolean,
    traceId: string,
    elapsedMs: number,
    output: any,
    error: string?,
}

export type AuditEntry = {
    seq: number,
    timestamp: number,
    traceId: string,
    invokerId: number,
    invokerName: string,
    command: string,
    rawInput: string,
    dryRun: boolean,
    ok: boolean,
    error: string?,
}

export type RemoteEnvelope = {
    action: string,
    payload: any?,
    traceId: string?,
}

export type RemoteResponse = {
    ok: boolean,
    action: string,
    traceId: string,
    data: any?,
    error: string?,
    retryAfter: number?,
}

return {}
