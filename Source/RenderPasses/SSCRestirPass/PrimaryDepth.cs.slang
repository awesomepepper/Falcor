#include "RenderPasses/SSCRestirPass/SSCRestirCommon.slang"

RWTexture2D<uint> gMask;
RWTexture2DArray<PackedHitInfo> gFirstHit;
RWTexture2D<uint> gDepthMin;
RWTexture2D<uint> gDepthMax;

[numthreads(16, 16, 1)]
void main(uint3 tid : SV_DispatchThreadID)
{
    uint2 pixel = tid.xy;
    uint slot = tid.z;
    if (any(pixel >= gFrameDim) || slot >= gSlots)
        return;

    uint mask = gMask[pixel];
    if (!sscIsVisible(mask, slot))
        return;

    PackedHitInfo packed = gFirstHit[uint3(pixel, slot)];
    float3 position, normal;
    if (!sscHitPosition(packed, position, normal))
    {
        InterlockedMax(gDepthMax[pixel], 0x7f800000u);
        return;
    }

    float dist = length(position - gScene.camera.getPosition());
    if (!(dist > 0.f) || !isfinite(dist))
    {
        InterlockedMax(gDepthMax[pixel], 0x7f800000u);
        return;
    }

    uint bits = asuint(dist);
    InterlockedMin(gDepthMin[pixel], bits);
    InterlockedMax(gDepthMax[pixel], bits);
}
