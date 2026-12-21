#include "RenderPasses/SSCRestirPass/SSCRestirCommon.slang"

RWTexture2D<uint> gMask;
RWTexture2DArray<PackedHitInfo> gFirstHit;
RWTexture2DArray<float4> gRadiance;
RWTexture2D<float4> gOutput;

[numthreads(16, 16, 1)]
void main(uint3 tid : SV_DispatchThreadID)
{
    uint2 pixel = tid.xy;
    if (any(pixel >= gFrameDim))
        return;

    uint visible = sscVisible(gMask[pixel]);
    float3 sum = 0;
    uint count = 0u;
    while (visible != 0u)
    {
        uint slot = firstbitlow(visible);
        visible &= visible - 1u;
        float4 radiance = gRadiance[uint3(pixel, slot)];
        if (!sscValidRadiance(radiance))
            continue;
        sum += radiance.rgb;
        ++count;
    }
    gOutput[pixel] = count > 0u ? float4(sum / float(count), 1.f) : float4(0, 0, 0, 1);
}
