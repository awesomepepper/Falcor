#include "RenderPasses/SSCRestirPass/SSCRestirParams.slang"

RWTexture2D<uint> gMask;
RWTexture2DArray<float4> gRadiance;
RWStructuredBuffer<SSCReservoir> gReservoir;
RWTexture2D<uint> gGeometryRisk;
RWTexture2D<uint> gNewVisible;
RWTexture2D<uint> gHistogram;

groupshared uint bins[15];

uint requiredRefresh(uint2 pixel, uint visible)
{
    if (gResetRefresh != 0u || gGeometryRisk[pixel] != 0u)
        return visible;
    uint required = gNewVisible[pixel] & visible;
    if (visible != 0u && sscIsBaselinePixel(pixel))
        required |= 1u << sscBaselineSlot(visible);
    return required;
}

[numthreads(16, 16, 1)]
void main(uint3 tid : SV_DispatchThreadID, uint lane : SV_GroupIndex)
{
    if (lane < 15u)
        bins[lane] = 0u;
    GroupMemoryBarrierWithGroupSync();

    uint2 pixel = tid.xy;
    if (all(pixel < gFrameDim))
    {
        uint mask = gMask[pixel];
        uint visible = sscVisible(mask);
        uint required = requiredRefresh(pixel, visible);
        uint optional = visible & ~required;
        uint invalid = 0u;
        uint remain = optional;
        while (remain != 0u)
        {
            uint slot = firstbitlow(remain);
            remain &= remain - 1u;
            if (!sscReservoirIsValid(gReservoir[sscReservoirIndex(pixel, slot)]))
                invalid |= 1u << slot;
        }
        required |= invalid;
        optional &= ~invalid;
        InterlockedAdd(bins[0], countbits(required));
        InterlockedAdd(bins[1], countbits(optional));
    }

    GroupMemoryBarrierWithGroupSync();
    if (lane < 15u && bins[lane] != 0u)
        InterlockedAdd(gHistogram[uint2(lane, 0)], bins[lane]);
}
