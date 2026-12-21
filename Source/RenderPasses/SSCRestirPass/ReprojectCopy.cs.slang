#include "RenderPasses/SSCRestirPass/SSCRestirCommon.slang"

RWTexture2D<uint> gSrcMask;
RWTexture2DArray<PackedHitInfo> gSrcFirstHit;
RWTexture2DArray<float4> gSrcRadiance;
RWStructuredBuffer<SSCReservoir> gSrcReservoir;
RWTexture2D<uint> gDstMask;
RWTexture2DArray<PackedHitInfo> gDstFirstHit;
RWTexture2DArray<float4> gDstRadiance;
RWStructuredBuffer<SSCReservoir> gDstReservoir;
RWTexture2DArray<uint> gOwner;

[numthreads(16, 16, 1)]
void main(uint3 tid : SV_DispatchThreadID)
{
    uint2 pixel = tid.xy;
    if (any(pixel >= gFrameDim))
        return;

    uint mask = 0u;
    for (uint slot = 0u; slot < gSlots; ++slot)
    {
        uint owner = gHistoryValid != 0u ? gOwner[uint3(pixel, slot)] : 0u;
        if (owner == 0u)
        {
            gDstFirstHit[uint3(pixel, slot)] = (PackedHitInfo)0;
            gDstRadiance[uint3(pixel, slot)] = 0;
            gDstReservoir[sscReservoirIndex(pixel, slot)] = sscEmptyReservoir();
            continue;
        }

        uint sourceIndex = (owner & 0x7fffffffu) - 1u;
        uint srcPixelIndex = sourceIndex / gSlots;
        uint srcSlot = sourceIndex % gSlots;
        uint2 srcPixel = uint2(srcPixelIndex % gFrameDim.x, srcPixelIndex / gFrameDim.x);
        bool visible = (owner & 0x80000000u) != 0u;

        gDstFirstHit[uint3(pixel, slot)] = gSrcFirstHit[uint3(srcPixel, srcSlot)];
        gDstRadiance[uint3(pixel, slot)] = gSrcRadiance[uint3(srcPixel, srcSlot)];
        gDstReservoir[sscReservoirIndex(pixel, slot)] = gSrcReservoir[sscReservoirIndex(srcPixel, srcSlot)];
        mask |= 1u << slot;
        if (visible)
            mask |= 1u << (slot + gSlots);
    }
    gDstMask[pixel] = mask;
}
