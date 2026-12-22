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
    // Streaming RIS: a canonical sample has M=1 and W=1, so its weight is the target.
    float currentTarget = max(current.radianceTarget.w, 0.f);
    float sumWeight = currentTarget;
    float mergedM = 1.f;

    bool newlyVisible = (gNewVisible[pixel] & (1u << slot)) != 0u;
    if (gHistoryValid != 0u && !newlyVisible)
    {
        SSCReservoir history = gReservoirIn[sscReservoirIndex(pixel, slot)];
        if (sscReservoirIsValid(history))
        {
            float3 shiftedRadiance;
            float shiftedTarget;
            float jacobian;
            bool shifted = sscReplayShift(packed, history, gMaxBounces, shiftedRadiance, shiftedTarget, jacobian);
            if (shifted)
            {
                float historyM = max(history.stats.y, 1.f);
                float historyW = max(history.stats.x, 0.f);
                // Previous reservoir weight is target * W * M. Temporal replay is identity,
                // so the same form stays unbiased and does not brighten over frames.
                float weight = max(shiftedTarget, 0.f) * historyW * historyM * max(jacobian, 0.f);
                float rnd = sscDither(pixel, slot + 19u);
                if (sumWeight + weight > 0.f && rnd * (sumWeight + weight) >= sumWeight)
                {
                    current.radianceTarget = float4(shiftedRadiance, shiftedTarget);
                    current.stats.z = history.stats.z;
                    current.reconnectPosRough = history.reconnectPosRough;
                    current.reconnectNormalMetal = history.reconnectNormalMetal;
                    current.reconnectWiTrans = history.reconnectWiTrans;
                    current.reconnectThpInstance = history.reconnectThpInstance;
                    current.reconnectPrimBary = history.reconnectPrimBary;
                }
                sumWeight += weight;
                mergedM = 1.f + historyM;
            }
        }
    }

    float selectedTarget = max(current.radianceTarget.w, 0.f);
    // Divide by the uncapped sample count. Clamping M while still adding a new
    // canonical sample made W too large once history reached gMaxConfidence.
    current.stats.x = (selectedTarget > 0.f && mergedM > 0.f) ? (sumWeight / (selectedTarget * mergedM)) : 0.f;
    current.stats.y = min(mergedM, gMaxConfidence);
    gReservoirOut[sscReservoirIndex(pixel, slot)] = current;
}
