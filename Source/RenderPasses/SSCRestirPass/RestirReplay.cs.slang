#include "RenderPasses/SSCRestirPass/SSCRestirCommon.slang"

RWTexture2D<uint> gMask;
RWTexture2DArray<PackedHitInfo> gFirstHit;
RWTexture2DArray<float4> gRadiance;
RWTexture2D<uint> gShadeMask;
RWStructuredBuffer<SSCReservoir> gReservoir;

[numthreads(16, 16, 1)]
void main(uint3 tid : SV_DispatchThreadID)
{
    uint2 pixel = tid.xy;
    if (any(pixel >= gFrameDim))
        return;

    uint visible = sscVisible(gMask[pixel]);
    uint refreshed = gShadeMask[pixel];
    while (visible != 0u)
    {
        uint slot = firstbitlow(visible);
        visible &= visible - 1u;
        if ((refreshed & (1u << slot)) != 0u)
            continue;

        SSCReservoir reservoir = gReservoir[sscReservoirIndex(pixel, slot)];
        if (!sscReservoirIsValid(reservoir))
        {
            gRadiance[uint3(pixel, slot)] = float4(0, 0, 0, 1);
            continue;
        }

        PackedHitInfo packed = gFirstHit[uint3(pixel, slot)];
        float3 radiance;
        float target;
        if (!sscShiftReplay(packed, asuint(reservoir.stats.z), gMaxBounces, radiance, target))
        {
            reservoir.stats.w = 0;
            gReservoir[sscReservoirIndex(pixel, slot)] = reservoir;
            gRadiance[uint3(pixel, slot)] = float4(0, 0, 0, 1);
            continue;
        }

        float3 estimate = radiance * max(reservoir.stats.x, 0.f);
        if (!all(isfinite(estimate)))
            estimate = 0;
        gRadiance[uint3(pixel, slot)] = float4(estimate, 1.f);
    }
}
