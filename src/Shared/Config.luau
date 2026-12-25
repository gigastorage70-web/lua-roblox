--!strict

local Config = {}

Config.FRAMEWORK_NAME = "ForgeCore"
Config.FRAMEWORK_VERSION = "1.0.0"

Config.DATASTORE = {
    storeName = "ForgeCore_PlayerState_v1",
    keyPrefix = "player_",
    schemaVersion = 2,
    maxRetries = 4,
    baseBackoffSec = 0.25,
    maxBackoffSec = 4.0,
    autosaveIntervalSec = 60,
    lockTimeoutSec = 180,
}

Config.LIMITS = {
    maxCoins = 1_000_000_000,
    maxLevel = 500,
    maxXp = 100_000_000,
    maxFlags = 64,
    maxStringLen = 256,
    maxRemoteDepth = 4,
    maxRemoteKeys = 24,
    logBufferSize = 250,
    auditBufferSize = 200,
}

Config.REMOTE = {
    folderName = "ForgeCoreRemotes",
    dispatchFunctionName = "Dispatch",
    eventName = "ServerEvent",
    defaultRateCapacity = 12,
    defaultRateRefillPerSec = 4,
    commandRateCapacity = 6,
    commandRateRefillPerSec = 2,
}

Config.ROLES = {
    player = 0,
    tester = 1,
    moderator = 2,
    admin = 3,
    owner = 4,
} :: { [string]: number }

-- Seeded privileged user IDs for production servers; override via Bootstrap options.
Config.ADMIN_USER_IDS = {} :: { [number]: string }

Config.DEFAULT_PLAYER_DATA = {
    schemaVersion = 2,
    coins = 100,
    level = 1,
    xp = 0,
    role = "player",
    flags = {
        onboardingComplete = false,
    },
    updatedAt = 0,
}

return table.freeze(Config)
