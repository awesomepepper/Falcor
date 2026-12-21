#include "RenderPasses/SSCRestirPass/SSCRestirCommon.slang"

RWTexture2D<uint> gMask;
RWTexture2DArray<PackedHitInfo> gFirstHit;
RWTexture2DArray<float4> gRadiance;
RWTexture2D<uint> gNewVisible;
RWStructuredBuffer<SSCReservoir> gReservoirIn;
RWStructuredBuffer<SSCReservoir> gReservoirOut;
RWStructuredBuffer<uint> gWorklist;
RWStructuredBuffer<uint> gWorklistState;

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
    uint seed = sscHash(uint3(pixel, slot + gSampleIndex * 17u + gRngSeed));
    float3 missDir = sscPrimaryRay(pixel, float2(0.5f)).dir;
    SSCPathResult canonical = sscTracePathFromHit(packed, seed, gMaxBounces, missDir);
    SSCReservoir current = sscMakeReservoir(canonical, 1.f);
    current.stats.x = 1.f; // sumWeight before finalize

    bool newlyVisible = (gNewVisible[pixel] & (1u << slot)) != 0u;
    if (gHistoryValid != 0u && !newlyVisible)
    {
        SSCReservoir history = gReservoirIn[sscReservoirIndex(pixel, slot)];
        if (sscReservoirIsValid(history))
        {
            float3 shiftedRadiance;
            float shiftedTarget;
            float jacobian;
            bool shifted = sscHybridShift(packed, history, gMaxBounces, shiftedRadiance, shiftedTarget, jacobian);
            float currentConf = 1.f;
            float historyConf = max(history.stats.y, 0.f);
            float currentMIS = sscPairwiseMIS(currentConf, current.radianceTarget.w, historyConf, shifted ? shiftedTarget : 0.f, jacobian);
            current.stats.x = currentMIS * max(current.radianceTarget.w, 0.f);

            if (shifted)
            {
                float historyMIS = sscPairwiseMIS(historyConf, shiftedTarget, currentConf, current.radianceTarget.w, 1.f);
                float weight = historyMIS * shiftedTarget * max(history.stats.x, 0.f) * jacobian;
                float rnd = sscDither(pixel, slot + 19u);
                if (current.stats.x + weight > 0.f && rnd * (current.stats.x + weight) >= current.stats.x)
                {
                    current.radianceTarget = float4(shiftedRadiance, shiftedTarget);
                    current.stats.z = history.stats.z;
                    current.reconnectPosRough = history.reconnectPosRough;
                    current.reconnectNormalMetal = history.reconnectNormalMetal;
                    current.reconnectWiTrans = history.reconnectWiTrans;
                    current.reconnectThpInstance = history.reconnectThpInstance;
                    current.reconnectPrimBary = history.reconnectPrimBary;
                }
                current.stats.x += weight;
                current.stats.y = min(currentConf + historyConf, gMaxConfidence);
            }
        }
    }

    sscFinalizeReservoir(current);
    gReservoirOut[sscReservoirIndex(pixel, slot)] = current;
    // Keep previous radiance until spatial reuse writes the filtered estimate.
}
