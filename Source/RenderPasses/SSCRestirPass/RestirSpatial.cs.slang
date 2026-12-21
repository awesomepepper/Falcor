#include "RenderPasses/SSCRestirPass/SSCRestirCommon.slang"

RWTexture2D<uint> gMask;
RWTexture2DArray<PackedHitInfo> gFirstHit;
RWTexture2DArray<float4> gRadianceIn;
RWTexture2DArray<float4> gRadiance;
RWTexture2D<uint> gShadeMask;
RWTexture2D<uint> gNewVisible;
RWStructuredBuffer<SSCReservoir> gReservoirIn;
RWStructuredBuffer<SSCReservoir> gReservoirOut;
RWStructuredBuffer<uint> gWorklist;
RWStructuredBuffer<uint> gWorklistState;

bool sscPlaneCompatible(float3 p0, float3 n0, float3 p1, float3 n1)
{
    if (dot(n0, n1) < 0.9f)
        return false;
    float dist = abs(dot(n0, p1 - p0));
    return dist <= 0.05f * max(length(p0 - gScene.camera.getPosition()), 1.f);
}

uint sscSelectDonorSlot(uint2 donorPixel, float3 recvPos, float3 recvN)
{
    uint updated = gShadeMask[donorPixel] & sscVisible(gMask[donorPixel]);
    uint best = kSSCInvalidID;
    float bestScore = -1.f;
    while (updated != 0u)
    {
        uint slot = firstbitlow(updated);
        updated &= updated - 1u;
        float3 pos, n;
        if (!sscHitPosition(gFirstHit[uint3(donorPixel, slot)], pos, n))
            continue;
        if (!sscPlaneCompatible(recvPos, recvN, pos, n))
            continue;
        float score = saturate(dot(recvN, n));
        if (score > bestScore)
        {
            bestScore = score;
            best = slot;
        }
    }
    return best;
}

bool sscLatticeDonor(uint2 pixel, uint candidate, out uint2 donorPixel)
{
    donorPixel = pixel;
    uint size = sscBaselineSize();
    uint2 local = pixel % size;
    // Search nearby pixels that belong to the rotating baseline lattice.
    uint found = 0u;
    int radius = 8;
    for (int y = -radius; y <= radius; ++y)
    for (int x = -radius; x <= radius; ++x)
    {
        if (x == 0 && y == 0)
            continue;
        int2 p = int2(pixel) + int2(x, y);
        if (any(p < 0) || any(p >= int2(gFrameDim)))
            continue;
        if (!sscIsBaselinePixel(uint2(p)))
            continue;
        if ((gShadeMask[uint2(p)] & sscVisible(gMask[uint2(p)])) == 0u)
            continue;
        if (found == candidate)
        {
            donorPixel = uint2(p);
            return true;
        }
        ++found;
    }
    return false;
}

bool sscAdaptiveDonor(uint2 pixel, uint candidate, uint salt, out uint2 donorPixel)
{
    donorPixel = pixel;
    uint found = 0u;
    for (uint probe = 0u; probe < gAdaptiveMaxProbes; ++probe)
    {
        uint h = sscHash(uint3(pixel, salt + probe + gSampleIndex));
        int2 offset = int2(int(h % 17u) - 8, int((h >> 8) % 17u) - 8);
        int2 p = int2(pixel) + offset;
        if (any(p < 0) || any(p >= int2(gFrameDim)) || all(uint2(p) == pixel))
            continue;
        if ((gShadeMask[uint2(p)] & sscVisible(gMask[uint2(p)])) == 0u)
            continue;
        if (found == candidate)
        {
            donorPixel = uint2(p);
            return true;
        }
        ++found;
    }
    return false;
}

[numthreads(64, 1, 1)]
void main(uint3 tid : SV_DispatchThreadID)
{
    uint index = tid.x;
    if (index >= gWorklistState[0])
        return;

    uint packedWork = gWorklist[index];
    uint slot = packedWork & 15u;
    uint pixelIndex = packedWork >> 4;
    uint2 pixel = uint2(pixelIndex % gFrameDim.x, pixelIndex / gFrameDim.x);
    if (any(pixel >= gFrameDim) || slot >= gSlots)
        return;

    PackedHitInfo packed = gFirstHit[uint3(pixel, slot)];
    SSCReservoir current = gReservoirIn[sscReservoirIndex(pixel, slot)];
    float3 recvPos, recvN;
    bool mesh = sscHitPosition(packed, recvPos, recvN);

    uint latticeCount = gSpatialMode == 0u ? 0u : (gSpatialSamples - min(gAdaptiveSpatialSamples, gSpatialSamples));
    uint adaptiveCount = gSpatialMode == 2u ? min(gAdaptiveSpatialSamples, gSpatialSamples) : (gSpatialMode == 0u ? gSpatialSamples : 0u);

    for (uint i = 0u; i < latticeCount + adaptiveCount; ++i)
    {
        uint2 donorPixel;
        bool found = i < latticeCount ? sscLatticeDonor(pixel, i, donorPixel) : sscAdaptiveDonor(pixel, i - latticeCount, 91u + i, donorPixel);
        if (!found)
            continue;
        uint donorSlot = mesh ? sscSelectDonorSlot(donorPixel, recvPos, recvN) : kSSCInvalidID;
        if (donorSlot == kSSCInvalidID)
            continue;

        SSCReservoir donor = gReservoirIn[sscReservoirIndex(donorPixel, donorSlot)];
        if (!sscReservoirIsValid(donor))
            continue;

        float3 shiftedRadiance;
        float shiftedTarget;
        float jacobian;
        if (!sscHybridShift(packed, donor, gMaxBounces, shiftedRadiance, shiftedTarget, jacobian))
            continue;

        float currentConf = max(current.stats.y, 1.f);
        float donorConf = max(donor.stats.y, 0.f);
        float mis = sscPairwiseMIS(donorConf, shiftedTarget, currentConf, current.radianceTarget.w, jacobian);
        float weight = mis * shiftedTarget * max(donor.stats.x, 0.f) * jacobian;
        float rnd = sscDither(pixel, slot + 33u + i);
        float sum = current.stats.x * max(current.radianceTarget.w, 1e-6f) * currentConf + weight;
        if (sum > 0.f && rnd * sum >= current.stats.x * max(current.radianceTarget.w, 1e-6f) * currentConf)
        {
            current.radianceTarget = float4(shiftedRadiance, shiftedTarget);
            current.stats.z = donor.stats.z;
            current.reconnectPosRough = donor.reconnectPosRough;
            current.reconnectNormalMetal = donor.reconnectNormalMetal;
            current.reconnectWiTrans = donor.reconnectWiTrans;
            current.reconnectThpInstance = donor.reconnectThpInstance;
            current.reconnectPrimBary = donor.reconnectPrimBary;
        }
        current.stats.y = min(currentConf + donorConf, gMaxConfidence);
        current.stats.x = current.radianceTarget.w > 0.f ? sum / (current.stats.y * current.radianceTarget.w) : 0.f;
    }

    gReservoirOut[sscReservoirIndex(pixel, slot)] = current;

    float3 estimate = current.radianceTarget.rgb * max(current.stats.x, 0.f);
    if (!all(isfinite(estimate)))
        estimate = 0;

    float roughness = current.reconnectPosRough.w;
    float metallic = current.reconnectNormalMetal.w;
    float transmission = current.reconnectWiTrans.w;
    float minAlpha = gMaterialFeedback != 0u ? sscMaterialMinAlpha(metallic, transmission, roughness) : 0.f;
    float4 previous = 0;
    bool newlyVisible = (gNewVisible[pixel] & (1u << slot)) != 0u;
    if (gHistoryValid != 0u && !newlyVisible)
        previous = gRadianceIn[uint3(pixel, slot)];
    gRadiance[uint3(pixel, slot)] = sscTemporalFilter(previous, estimate, minAlpha, gMaxSampleHistory);
}
