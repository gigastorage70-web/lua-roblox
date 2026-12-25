--!strict

type Bucket = {
    tokens: number,
    lastRefill: number,
    lastSeen: number,
}

export type RateLimiterOptions = {
    capacity: number,
    refillPerSec: number,
    clock: (() -> number)?,
}

export type RateLimiter = {
    check: (self: RateLimiter, key: string, cost: number?) -> (boolean, number, number),
    reset: (self: RateLimiter, key: string) -> (),
    prune: (self: RateLimiter, maxIdleSec: number) -> number,
    getStats: (
        self: RateLimiter
    ) -> {
        capacity: number,
        refillPerSec: number,
        activeKeys: number,
        allowed: number,
        throttled: number,
    },
}

local RateLimiter = {}
RateLimiter.__index = RateLimiter

function RateLimiter.new(options: RateLimiterOptions): RateLimiter
    assert(options.capacity > 0, "RateLimiter capacity must be > 0")
    assert(options.refillPerSec >= 0, "RateLimiter refillPerSec must be >= 0")

    local self = setmetatable({
        _capacity = options.capacity,
        _refillPerSec = options.refillPerSec,
        _clock = options.clock or os.clock,
        _buckets = {} :: { [string]: Bucket },
        _allowed = 0,
        _throttled = 0,
    }, RateLimiter)
    return (self :: any) :: RateLimiter
end

function RateLimiter.check(self: any, key: string, cost: number?): (boolean, number, number)
    local spend = cost or 1
    if spend <= 0 then
        return true, 0, self._capacity
    end

    local now = self._clock()
    local bucket: Bucket? = self._buckets[key]
    if bucket == nil then
        bucket = {
            tokens = self._capacity,
            lastRefill = now,
            lastSeen = now,
        }
        self._buckets[key] = bucket
    end

    local b = bucket :: Bucket
    local elapsed = math.max(0, now - b.lastRefill)
    if elapsed > 0 and self._refillPerSec > 0 then
        b.tokens = math.min(self._capacity, b.tokens + elapsed * self._refillPerSec)
        b.lastRefill = now
    end
    b.lastSeen = now

    if b.tokens >= spend then
        b.tokens -= spend
        self._allowed += 1
        return true, 0, b.tokens
    end

    self._throttled += 1
    local deficit = spend - b.tokens
    local retryAfter = if self._refillPerSec > 0 then deficit / self._refillPerSec else math.huge
    return false, retryAfter, b.tokens
end

function RateLimiter.reset(self: any, key: string)
    self._buckets[key] = nil
end

function RateLimiter.prune(self: any, maxIdleSec: number): number
    local now = self._clock()
    local removed = 0
    for key, bucket in pairs(self._buckets) do
        if now - bucket.lastSeen >= maxIdleSec then
            self._buckets[key] = nil
            removed += 1
        end
    end
    return removed
end

function RateLimiter.getStats(self: any)
    local active = 0
    for _ in pairs(self._buckets) do
        active += 1
    end
    return {
        capacity = self._capacity,
        refillPerSec = self._refillPerSec,
        activeKeys = active,
        allowed = self._allowed,
        throttled = self._throttled,
    }
end

return RateLimiter
