#include "RenderPasses/SSCRestirPass/SSCRestirParams.slang"

RWTexture2D<uint> gMask;
RWTexture2DArray<float4> gRadiance;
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
        InterlockedAdd(bins[0], countbits(required));
        uint optional = visible & ~required;
        while (optional != 0u)
        {
            uint slot = firstbitlow(optional);
            optional &= optional - 1u;
            float count = gMaterialFeedback != 0u ? gRadiance[uint3(pixel, slot)].a : 0.f;
            uint bin = gMaterialFeedback != 0u ? sscRefreshBin(count) : 1u;
            InterlockedAdd(bins[bin], 1u);
        }
    }

    GroupMemoryBarrierWithGroupSync();
    if (lane < 15u && bins[lane] != 0u)
        InterlockedAdd(gHistogram[uint2(lane, 0)], bins[lane]);
}
