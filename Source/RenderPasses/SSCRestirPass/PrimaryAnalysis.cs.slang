#include "RenderPasses/SSCRestirPass/SSCRestirCommon.slang"

RWTexture2D<uint> gMask;
RWTexture2D<uint> gDepthMin;
RWTexture2D<uint> gDepthMax;
RWTexture2D<uint> gDepthSlope;
RWTexture2D<uint2> gAnalysis;
RWTexture2D<uint> gGeometryRisk;

[numthreads(16, 16, 1)]
void main(uint3 tid : SV_DispatchThreadID)
{
    uint2 pixel = tid.xy;
    if (any(pixel >= gFrameDim))
        return;

    uint mask = gMask[pixel];
    uint occupied = sscOccupied(mask);
    uint visible = sscVisible(mask);
    uint traceMask = 0u;

    if (gTracingMode == 1u)
        traceMask = occupied;
    else if (gTracingMode == 0u)
    {
        if (occupied != 0u)
            traceMask = 1u << sscChooseNthBit(occupied, gSampleIndex % countbits(occupied));
    }
    else if (occupied != 0u && sscIsBaselinePixel(pixel))
    {
        uint slot = sscBaselineSlot(occupied);
        if (slot != kSSCInvalidID)
            traceMask |= 1u << slot;
    }

    float densitySum = 0.f;
    float densityWeight = 0.f;
    float minDistance = 3.402823466e38f;
    float maxDistance = 0.f;
    float closestSlope = 0.f;
    bool nonSurface = false;

    for (int oy = -1; oy <= 1; ++oy)
    for (int ox = -1; ox <= 1; ++ox)
    {
        int2 neighbour = int2(pixel) + int2(ox, oy);
        if (any(neighbour < 0) || any(neighbour >= int2(gFrameDim)))
            continue;
        uint nMask = gMask[uint2(neighbour)];
        float w = (ox == 0 && oy == 0) ? 4.f : 1.f;
        densitySum += w * float(countbits(sscOccupied(nMask)));
        densityWeight += w;

        uint minBits = gDepthMin[uint2(neighbour)];
        uint maxBits = gDepthMax[uint2(neighbour)];
        if (maxBits == 0x7f800000u)
            nonSurface = true;
        if (minBits != 0x7f800000u)
        {
            float minDist = asfloat(minBits);
            if (maxBits != 0x7f800000u)
                maxDistance = max(maxDistance, asfloat(maxBits));
            if (minDist < minDistance)
            {
                minDistance = minDist;
                closestSlope = asfloat(gDepthSlope[uint2(neighbour)]);
            }
        }
    }

    bool geometryRisk = false;
    if (minDistance < 3.402823466e38f)
    {
        float threshold = (1.f + gEdgeEpsilon) * (minDistance + 2.f * closestSlope);
        geometryRisk = nonSurface || maxDistance >= threshold;
    }
    gGeometryRisk[pixel] = geometryRisk ? 1u : 0u;
    if (gTracingMode == 2u && geometryRisk)
        traceMask |= occupied;

    float desired = clamp(gTargetDensity, 1.f, float(gSlots));
    float density = densityWeight > 0.f ? densitySum / densityWeight : 0.f;
    float error = desired - density;
    int delta = 0;
    if (visible == 0u)
        delta = 1;
    else if (abs(error) > gDensityTolerance)
        delta = int(sign(error) * ceil(abs(error)));

    int activeCount = int(countbits(sscActive(mask)));
    int occupiedCount = int(countbits(occupied));
    delta = clamp(delta, min(0, 1 - occupiedCount), int(gSlots) - activeCount);
    gAnalysis[pixel] = uint2(traceMask, asuint(delta));
}
