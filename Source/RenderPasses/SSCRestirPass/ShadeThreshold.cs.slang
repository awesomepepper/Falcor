#include "RenderPasses/SSCRestirPass/SSCRestirParams.slang"

RWTexture2D<uint> gHistogram;
RWTexture2D<uint4> gThreshold;

[numthreads(1, 1, 1)]
void main()
{
    float requestedF = max(gShadingRate, 0.f) * float(gFrameDim.x * gFrameDim.y);
    uint requested = uint(floor(requestedF + 0.5f));
    float remaining = float(requested);
    uint selectedBefore = 0u;
    uint crossingBin = 15u;
    float crossingProbability = 0.f;
    for (uint bin = 0u; bin < 15u; ++bin)
    {
        uint count = gHistogram[uint2(bin, 0)];
        if (remaining >= float(count))
        {
            remaining -= float(count);
            selectedBefore += count;
            continue;
        }
        crossingBin = bin;
        crossingProbability = count > 0u ? remaining / float(count) : 0.f;
        break;
    }
    gThreshold[uint2(0, 0)] = uint4(crossingBin, asuint(saturate(crossingProbability)), selectedBefore, requested);
}
