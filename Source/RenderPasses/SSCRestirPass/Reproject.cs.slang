#include "RenderPasses/SSCRestirPass/SSCRestirCommon.slang"

RWTexture2D<uint> gSrcMask;
RWTexture2DArray<PackedHitInfo> gSrcFirstHit;
RWTexture2DArray<float4> gSrcRadiance;
RWStructuredBuffer<SSCReservoir> gSrcReservoir;
RWTexture2DArray<uint> gOwner;

[numthreads(16, 16, 1)]
void main(uint3 tid : SV_DispatchThreadID)
{
    uint2 pixel = tid.xy;
    if (any(pixel >= gFrameDim) || gHistoryValid == 0u)
        return;

    uint mask = gSrcMask[pixel];
    uint occupied = sscOccupied(mask);
    if (occupied == 0u)
        return;

    uint pixelIndex = pixel.y * gFrameDim.x + pixel.x;
    for (uint slot = 0u; slot < gSlots; ++slot)
    {
        if ((occupied & (1u << slot)) == 0u)
            continue;

        PackedHitInfo packed = gSrcFirstHit[uint3(pixel, slot)];
        float3 position, normal;
        uint2 dstPixel;
        if (!sscHitPosition(packed, position, normal) || !sscProjectPosition(position, dstPixel))
            continue;

        bool visible = sscIsVisible(mask, slot);
        uint sourceIndex = pixelIndex * gSlots + slot;
        uint owner = (sourceIndex + 1u) & 0x7fffffffu;
        if (visible)
            owner |= 0x80000000u;

        bool reserved = false;
        for (uint dstSlot = 0u; dstSlot < gSlots; ++dstSlot)
        {
            uint original;
            InterlockedCompareExchange(gOwner[uint3(dstPixel, dstSlot)], 0u, owner, original);
            if (original == 0u)
            {
                reserved = true;
                break;
            }
        }
        if (!reserved && visible)
        {
            for (uint dstSlot = 0u; dstSlot < gSlots; ++dstSlot)
            {
                uint current = gOwner[uint3(dstPixel, dstSlot)];
                if ((current & 0x80000000u) != 0u)
                    continue;
                uint original;
                InterlockedCompareExchange(gOwner[uint3(dstPixel, dstSlot)], current, owner, original);
                if (original == current)
                    break;
            }
        }
    }
}
