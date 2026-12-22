#include "RenderPasses/SSCRestirPass/SSCRestirCommon.slang"

RWTexture2D<uint> gMask;
RWTexture2DArray<PackedHitInfo> gFirstHit;
RWTexture2DArray<float4> gRadianceIn;
RWTexture2DArray<float4> gRadiance;
RWTexture2D<uint> gShadeMask;
RWTexture2D<uint> gNewVisible;
RWStructuredBuffer<SSCReservoir> gReservoirIn;
RWStructuredBuffer<SSCReservoir> gReservoirDonor;
RWStructuredBuffer<SSCReservoir> gReservoirOut;
RWStructuredBuffer<uint> gWorklist;
RWStructuredBuffer<uint> gWorklistState;

SSCReservoir sscLoadSpatialDonor(uint2 donorPixel, uint slot)
{
    uint index = sscReservoirIndex(donorPixel, slot);
    // Refreshed donors already wrote this frame's temporal reservoir into scratch.
    // Unrefreshed donors keep the stored reservoir from the previous frame.
    if ((gShadeMask[donorPixel] & (1u << slot)) != 0u)
        return gReservoirIn[index];
    return gReservoirDonor[index];
}

bool sscPlaneCompatible(float3 p0, float3 n0, float3 p1, float3 n1)
{
    if (dot(n0, n1) < 0.9f)
        return false;
    float dist = abs(dot(n0, p1 - p0));
    return dist <= 0.05f * max(length(p0 - gScene.camera.getPosition()), 1.f);
}

uint sscSelectDonorSlot(uint2 donorPixel, float3 recvPos, float3 recvN)
{
    uint visible = sscVisible(gMask[donorPixel]);
    uint best = kSSCInvalidID;
    float bestScore = -1.f;
    while (visible != 0u)
    {
        uint slot = firstbitlow(visible);
        visible &= visible - 1u;
        float3 pos, n;
        if (!sscHitPosition(gFirstHit[uint3(donorPixel, slot)], pos, n))
            continue;
        if (!sscPlaneCompatible(recvPos, recvN, pos, n))
            continue;
        if (!sscReservoirIsValid(sscLoadSpatialDonor(donorPixel, slot)))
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
        if (sscVisible(gMask[uint2(p)]) == 0u)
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
        if (sscVisible(gMask[uint2(p)]) == 0u)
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

    // Spatial merges tested after the temporal W/M fix darkened Cornell from
    // luminance 0.57 to 0.25 on the first frame and then toward black. Keep the
    // temporal reservoir unchanged until a spatial weight that preserves energy
    // is measured.
    gReservoirOut[sscReservoirIndex(pixel, slot)] = current;

    float3 estimate = current.radianceTarget.rgb * max(current.stats.x, 0.f);
    if (!all(isfinite(estimate)))
        estimate = 0;
    gRadiance[uint3(pixel, slot)] = float4(estimate, 1.f);
}
