#include "RenderPasses/SSCRestirPass/SSCRestirCommon.slang"

RWTexture2D<uint> gMask;
RWTexture2DArray<PackedHitInfo> gFirstHit;
RWTexture2DArray<float4> gRadiance;
RWStructuredBuffer<SSCReservoir> gReservoir;
RWTexture2D<uint2> gAnalysis;
RWTexture2D<uint> gNewVisible;

bool sscTracePrimarySample(uint2 pixel, uint slot, out HitInfo hit)
{
    float hitT;
    hit = HitInfo();
    HitInfo backHit = HitInfo();
    // Keep the stored sample on the surface that the pixel center sees.
    // A jittered ray can land on a neighboring light or ceiling triangle and
    // then stay frozen there for the rest of a static sequence.
    Ray centerRay = sscPrimaryRay(pixel, float2(0.5f, 0.5f));
    HitInfo centerHit;
    if (sscTraceClosest(centerRay.origin, centerRay.dir, centerRay.tMax, centerHit, hitT))
    {
        if (sscHitFrontFacing(centerHit.pack()))
        {
            hit = centerHit;
            return true;
        }
        backHit = centerHit;
    }

    // Cover silhouette pixels whose center ray misses, and recover a
    // camera-facing hit when the center hit has a back-facing shading normal.
    for (uint attempt = 0u; attempt < 4u; ++attempt)
    {
        float2 jitter = clamp(sscHalton32(pixel, slot + attempt * 17u), 0.01f, 0.99f);
        Ray ray = sscPrimaryRay(pixel, jitter);
        HitInfo candidate;
        if (!sscTraceClosest(ray.origin, ray.dir, ray.tMax, candidate, hitT))
            continue;
        if (sscHitFrontFacing(candidate.pack()))
        {
            hit = candidate;
            return true;
        }
        backHit = candidate;
    }

    if (backHit.isValid())
    {
        hit = backHit;
        return true;
    }
    return false;
}

void sscStoreNewSample(uint2 pixel, uint slot, inout uint mask, inout uint newVisible)
{
    HitInfo hit;
    sscTracePrimarySample(pixel, slot, hit);
    gFirstHit[uint3(pixel, slot)] = hit.pack();
    gRadiance[uint3(pixel, slot)] = 0;
    gReservoir[sscReservoirIndex(pixel, slot)] = sscEmptyReservoir();
    mask = sscSetVisible(mask, slot);
    newVisible |= 1u << slot;
}

bool sscValidateSample(uint2 pixel, uint slot, inout PackedHitInfo packed, out bool hasReplacement, out PackedHitInfo replacement)
{
    hasReplacement = false;
    replacement = (PackedHitInfo)0;
    float3 position, normal;
    HitInfo cached = HitInfo(packed);
    float3 origin = gScene.camera.getPosition();
    float3 dir;
    float targetDistance = 1e38f;
    float tMax = 1e38f;
    if (cached.isValid())
    {
        if (!sscHitPosition(packed, position, normal))
            return false;
        float3 toTarget = position - origin;
        targetDistance = length(toTarget);
        if (targetDistance <= gMinRayDistance)
            return false;
        dir = normalize(toTarget);
        // dir is normalized, so tMax is a world-space distance to the cached hit.
        tMax = targetDistance * (1.f + gVisibilityEpsilon) + gMinRayDistance;
    }
    else
    {
        dir = sscPrimaryRay(pixel, float2(0.5f)).dir;
    }

    HitInfo traced;
    float hitT;
    bool found = sscTraceClosest(origin, dir, tMax, traced, hitT);
    replacement = traced.pack();
    hasReplacement = true;

    if (!cached.isValid())
        return !found;
    if (!sscHitFrontFacing(packed))
        return false;
    if (!found)
        return false;
    if (cached.getType() != HitType::Triangle || traced.getType() != HitType::Triangle)
        return cached.pack()[0] == traced.pack()[0];

    float3 tracedPos, tracedN;
    if (!sscHitPosition(traced.pack(), tracedPos, tracedN))
        return false;
    float tracedDistance = length(tracedPos - origin);
    float tolerance = max(gMinRayDistance, targetDistance * gVisibilityEpsilon);
    return abs(tracedDistance - targetDistance) <= tolerance;
}

[numthreads(16, 16, 1)]
void main(uint3 tid : SV_DispatchThreadID)
{
    uint2 pixel = tid.xy;
    if (any(pixel >= gFrameDim))
        return;

    uint mask = gMask[pixel];
    uint newVisible = 0u;
    uint2 analysis = gAnalysis[pixel];
    int delta = asint(analysis.y);

    if (delta > 0)
    {
        for (int i = 0; i < delta; ++i)
        {
            uint slot = sscAllocateSlot(mask, pixel, uint(i) + 0x1234u);
            if (slot == kSSCInvalidID)
                break;
            mask = sscMakeUninitialized(mask, slot);
        }
    }
    else if (delta < 0)
    {
        for (int i = 0; i < -delta; ++i)
        {
            uint occupied = sscOccupied(mask);
            if (countbits(occupied) <= 1u)
                break;
            uint candidates = occupied & ~sscVisible(mask);
            if (candidates == 0u)
                candidates = occupied;
            uint slot = sscChooseRandomBit(candidates, pixel, uint(i) + 0x9876u);
            mask = sscDisable(mask, slot);
        }
    }

    uint occupied = sscOccupied(mask);
    uint traceMask;
    if (gTracingMode == 0u)
    {
        uint candidates = sscUninitialized(mask);
        if (candidates == 0u)
            candidates = analysis.x & occupied;
        if (candidates == 0u)
            candidates = occupied;
        traceMask = candidates == 0u ? 0u : (1u << sscChooseRandomBit(candidates, pixel, 0x51A61E00u));
    }
    else
    {
        traceMask = (analysis.x & occupied) | sscUninitialized(mask);
        if (gTracingMode == 1u)
            traceMask |= occupied;
    }

    uint visibleMiss = sscVisible(mask);
    while (visibleMiss != 0u)
    {
        uint slot = firstbitlow(visibleMiss);
        visibleMiss &= visibleMiss - 1u;
        PackedHitInfo visiblePacked = gFirstHit[uint3(pixel, slot)];
        if (!HitInfo(visiblePacked).isValid() || !sscHitFrontFacing(visiblePacked))
            traceMask |= 1u << slot;
    }

    uint raysUsed = 0u;
    while (traceMask != 0u)
    {
        uint slot = firstbitlow(traceMask);
        traceMask &= ~(1u << slot);
        if (sscIsOccupied(mask, slot))
        {
            bool wasVisible = sscIsVisible(mask, slot);
            PackedHitInfo packed = gFirstHit[uint3(pixel, slot)];
            bool hasReplacement;
            PackedHitInfo replacement;
            bool valid = sscValidateSample(pixel, slot, packed, hasReplacement, replacement);
            if (hasReplacement)
                ++raysUsed;
            if (valid)
            {
                gFirstHit[uint3(pixel, slot)] = packed;
                mask = sscSetVisible(mask, slot);
                if (!wasVisible)
                    newVisible |= 1u << slot;
            }
            else
            {
                mask = sscSetInvisible(mask, slot);
                if (sscVisible(mask) == 0u && hasReplacement)
                {
                    if (HitInfo(replacement).isValid() && sscHitFrontFacing(replacement))
                    {
                        gFirstHit[uint3(pixel, slot)] = replacement;
                        gRadiance[uint3(pixel, slot)] = 0;
                        gReservoir[sscReservoirIndex(pixel, slot)] = sscEmptyReservoir();
                        mask = sscSetVisible(mask, slot);
                        newVisible |= 1u << slot;
                    }
                    else
                    {
                        sscStoreNewSample(pixel, slot, mask, newVisible);
                    }
                }
            }
        }
        else
        {
            sscStoreNewSample(pixel, slot, mask, newVisible);
            ++raysUsed;
        }
    }

    if (sscVisible(mask) == 0u && (gTracingMode != 0u || raysUsed == 0u))
    {
        uint candidates = sscOccupied(mask);
        uint slot = candidates != 0u ? sscChooseRandomBit(candidates, pixel, 0xBADC0DEu) : sscAllocateSlot(mask, pixel, 0xBADC0DEu);
        if (slot == kSSCInvalidID)
            slot = 0u;
        sscStoreNewSample(pixel, slot, mask, newVisible);
    }

    gNewVisible[pixel] = newVisible;
    gMask[pixel] = mask;
}
