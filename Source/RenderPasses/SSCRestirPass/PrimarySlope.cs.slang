#include "RenderPasses/SSCRestirPass/SSCRestirCommon.slang"

RWTexture2D<uint> gMask;
RWTexture2DArray<PackedHitInfo> gFirstHit;
RWTexture2D<uint> gDepthMin;
RWTexture2D<uint> gDepthSlope;

[numthreads(16, 16, 1)]
void main(uint3 tid : SV_DispatchThreadID)
{
    uint2 pixel = tid.xy;
    uint slot = tid.z;
    if (any(pixel >= gFrameDim) || slot >= gSlots)
        return;
    if (!sscIsVisible(gMask[pixel], slot))
        return;

    PackedHitInfo packed = gFirstHit[uint3(pixel, slot)];
    float3 position, normal;
    if (!sscHitPosition(packed, position, normal))
        return;

    float3 origin = gScene.camera.getPosition();
    float dist = length(position - origin);
    if (!(dist > 0.f) || !isfinite(dist) || asuint(dist) != gDepthMin[pixel])
        return;

    uint2 other = min(pixel + 1u, gFrameDim - 1u);
    float3 dir0 = gScene.camera.computeRayPinhole(pixel, gFrameDim, false).dir;
    float3 dir1 = gScene.camera.computeRayPinhole(other, gFrameDim, false).dir;
    float pixelAngle = acos(clamp(dot(dir0, dir1), -1.f, 1.f));
    float3 towardCamera = normalize(origin - position);
    float cosTheta = clamp(abs(dot(normalize(normal), towardCamera)), 1e-5f, 1.f);
    float theta = acos(cosTheta);
    float denom = cos(theta - pixelAngle);
    float slope = abs(denom) < 1e-5f ? dist : dist * abs(1.f - cosTheta / denom);
    if (!isfinite(slope) || slope < 0.f)
        slope = dist;
    InterlockedMax(gDepthSlope[pixel], asuint(slope));
}
