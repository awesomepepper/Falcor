/***************************************************************************
 # Copyright (c) 2015-26, NVIDIA CORPORATION. All rights reserved.
 #
 # Redistribution and use in source and binary forms, with or without
 # modification, are permitted provided that the following conditions
 # are met:
 #  * Redistributions of source code must retain the above copyright
 #    notice, this list of conditions and the following disclaimer.
 **************************************************************************/
#pragma once

static const uint kSSCInvalidID = 0xffffffffu;
static const uint kSSCMaxSlots = 16u;
static const uint kSSCHistogramBins = 15u;
static const uint kSSCReservoirValid = 1u;
static const float kSSCNonSurfaceDepth = asfloat(0x7f800000u);

cbuffer SSCConstants
{
    uint2 gFrameDim;
    uint gSlots;
    uint gSampleIndex;
    uint gRngSeed;
    uint gHistoryValid;
    uint gResetRefresh;
    uint gTracingMode; // 0 single, 1 multi, 2 adaptive
    uint gBaselineSize;
    uint gSpatialSamples;
    uint gAdaptiveSpatialSamples;
    uint gAdaptiveMaxProbes;
    uint gMaxBounces;
    uint gMaterialFeedback;
    uint gSpatialMode; // 0 restir, 1 lattice, 2 lattice+adaptive
    uint gUseAnalyticLights;
    uint gUseEmissiveLights;
    uint gUseEnvLight;
    float gTargetDensity;
    float gDensityTolerance;
    float gShadingRate;
    float gVisibilityEpsilon;
    float gEdgeEpsilon;
    float gMaxSampleHistory;
    float gMinRayDistance;
    float gMaxConfidence;
};

struct SSCReservoir
{
    float4 radianceTarget;      ///< rgb radiance, target function
    float4 stats;               ///< ucw, confidence, asfloat(seed), asfloat(flags)
    float4 reconnectPosRough;   ///< reconnection position, primary roughness
    float4 reconnectNormalMetal;
    float4 reconnectWiTrans;
    float4 reconnectThpInstance;
    uint4 reconnectPrimBary;    ///< prim, asuint(bary.x), asuint(bary.y), pathLength
};

uint sscSlotBits()
{
    return gSlots >= 32u ? 0xffffffffu : ((1u << gSlots) - 1u);
}

uint sscOccupied(uint mask) { return mask & sscSlotBits(); }
uint sscVisibility(uint mask) { return (mask >> gSlots) & sscSlotBits(); }
uint sscVisible(uint mask) { return sscOccupied(mask) & sscVisibility(mask); }
uint sscActive(uint mask) { return sscOccupied(mask) | sscVisibility(mask); }
uint sscUninitialized(uint mask) { return (~sscOccupied(mask)) & sscVisibility(mask) & sscSlotBits(); }

bool sscIsOccupied(uint mask, uint slot) { return (sscOccupied(mask) & (1u << slot)) != 0u; }
bool sscIsVisible(uint mask, uint slot) { return (sscVisible(mask) & (1u << slot)) != 0u; }

uint sscSetVisible(uint mask, uint slot)
{
    return mask | (1u << slot) | (1u << (slot + gSlots));
}

uint sscSetInvisible(uint mask, uint slot)
{
    return (mask | (1u << slot)) & ~(1u << (slot + gSlots));
}

uint sscMakeUninitialized(uint mask, uint slot)
{
    return (mask & ~(1u << slot)) | (1u << (slot + gSlots));
}

uint sscDisable(uint mask, uint slot)
{
    return mask & ~(1u << slot) & ~(1u << (slot + gSlots));
}

uint sscHash(uint3 v)
{
    v = ((v >> 8u) ^ v.yzx) * 1103515245u;
    v = ((v >> 8u) ^ v.yzx) * 1103515245u;
    return v.x ^ v.y ^ v.z;
}

uint sscChooseNthBit(uint bits, uint n)
{
    uint count = countbits(bits);
    if (count == 0u)
        return kSSCInvalidID;
    n %= count;
    for (uint i = 0u; i < n; ++i)
        bits &= ~(1u << firstbitlow(bits));
    return firstbitlow(bits);
}

uint sscChooseRandomBit(uint bits, uint2 pixel, uint salt)
{
    uint count = countbits(bits);
    if (count == 0u)
        return kSSCInvalidID;
    uint n = sscHash(uint3(pixel, gSampleIndex + salt + gRngSeed)) % count;
    return sscChooseNthBit(bits, n);
}

uint sscAllocateSlot(uint mask, uint2 pixel, uint salt)
{
    uint freeBits = (~sscActive(mask)) & sscSlotBits();
    if (freeBits != 0u)
        return sscChooseRandomBit(freeBits, pixel, salt);
    uint invisible = sscOccupied(mask) & ~sscVisible(mask);
    if (invisible != 0u)
        return sscChooseRandomBit(invisible, pixel, salt);
    return kSSCInvalidID;
}

uint sscBaselineSize() { return clamp(gBaselineSize, 1u, 16u); }
uint sscBaselineArea() { uint s = sscBaselineSize(); return s * s; }

bool sscIsBaselinePixel(uint2 pixel)
{
    uint size = sscBaselineSize();
    uint2 local = pixel % size;
    return (local.y * size + local.x) == (gSampleIndex % sscBaselineArea());
}

uint sscBaselineSlot(uint candidates)
{
    if (candidates == 0u)
        return kSSCInvalidID;
    return sscChooseNthBit(candidates, gSampleIndex / sscBaselineArea());
}

float sscRadicalInverse(uint index, uint base)
{
    float invBase = 1.f / float(base);
    float factor = invBase;
    float value = 0.f;
    while (index != 0u)
    {
        value += float(index % base) * factor;
        index /= base;
        factor *= invBase;
    }
    return value;
}

float2 sscHalton32(uint2 pixel, uint slot)
{
    uint index = (gSampleIndex + slot * 7u) % 32u + 1u;
    float2 halton = float2(sscRadicalInverse(index, 2u), sscRadicalInverse(index, 3u));
    float2 rotation = float2(
        float(sscHash(uint3(pixel, gRngSeed ^ 0xA511E9B3u))),
        float(sscHash(uint3(pixel, gRngSeed ^ 0x63D83595u)))
    ) / float(0xffffffffu);
    return frac(halton + rotation);
}

float sscDither(uint2 pixel, uint slot)
{
    return float(sscHash(uint3(pixel, gSampleIndex * 37u + gRngSeed + slot * 0x9E3779B9u))) / float(0xffffffffu);
}

bool sscValidRadiance(float4 value)
{
    return value.a > 0.f && all(isfinite(value));
}

float sscMaterialMinAlpha(float metallic, float transmittance, float roughness)
{
    if (metallic > 1e-3f || transmittance > 1e-3f || roughness < 0.999f)
        return lerp(0.5f, 0.1f, saturate(roughness));
    return 0.f;
}

float4 sscTemporalFilter(float4 oldValue, float3 newColor, float materialMinAlpha, float maxSampleHistory)
{
    if (!sscValidRadiance(oldValue) || maxSampleHistory == 1.f)
        return float4(newColor, 1.f);

    float historyMinAlpha = maxSampleHistory > 0.f ? 1.f / maxSampleHistory : 0.f;
    float minAlpha = max(historyMinAlpha, materialMinAlpha);
    float alpha = max(minAlpha, 1.f / (oldValue.a + 1.f));
    float effectiveCount;
    if (alpha > minAlpha || minAlpha == 0.f)
        effectiveCount = oldValue.a + 1.f;
    else
        effectiveCount = oldValue.a / (alpha * alpha * oldValue.a + (1.f - alpha) * (1.f - alpha));
    return float4(lerp(oldValue.rgb, newColor, alpha), effectiveCount);
}

uint sscRefreshBin(float historyCount)
{
    if (!isfinite(historyCount) || historyCount <= 1.f)
        return 1u;
    return 1u + min(uint(floor(2.f * log2(historyCount))), 13u);
}

uint sscReservoirIndex(uint2 pixel, uint slot)
{
    return (pixel.y * gFrameDim.x + pixel.x) * gSlots + slot;
}

bool sscReservoirIsValid(SSCReservoir r)
{
    return (asuint(r.stats.w) & kSSCReservoirValid) != 0u;
}

SSCReservoir sscEmptyReservoir()
{
    SSCReservoir r;
    r.radianceTarget = 0;
    r.stats = 0;
    r.reconnectPosRough = 0;
    r.reconnectNormalMetal = 0;
    r.reconnectWiTrans = 0;
    r.reconnectThpInstance = 0;
    r.reconnectPrimBary = 0;
    return r;
}
