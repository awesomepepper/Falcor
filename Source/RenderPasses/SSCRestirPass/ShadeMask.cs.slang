#include "RenderPasses/SSCRestirPass/SSCRestirParams.slang"

RWTexture2D<uint> gMask;
RWTexture2DArray<float4> gRadiance;
RWStructuredBuffer<SSCReservoir> gReservoir;
RWTexture2D<uint> gGeometryRisk;
RWTexture2D<uint> gNewVisible;
RWTexture2D<uint4> gThreshold;
RWTexture2D<uint> gShadeMask;
RWStructuredBuffer<uint> gWorklist;
RWStructuredBuffer<uint> gWorklistState;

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
void main(uint3 tid : SV_DispatchThreadID)
{
    uint2 pixel = tid.xy;
    if (any(pixel >= gFrameDim))
        return;

    uint visible = sscVisible(gMask[pixel]);
    uint selected = requiredRefresh(pixel, visible);
    uint4 cutoff = gThreshold[uint2(0, 0)];
    uint optional = visible & ~selected;
    uint remain = optional;
    while (remain != 0u)
    {
        uint slot = firstbitlow(remain);
        remain &= remain - 1u;
        if (!sscReservoirIsValid(gReservoir[sscReservoirIndex(pixel, slot)]))
            selected |= 1u << slot;
    }
    optional = visible & ~selected;
    while (optional != 0u)
    {
        uint slot = firstbitlow(optional);
        optional &= optional - 1u;
        // Optional refresh uses one value-independent bin. The threshold pass
        // spends the remaining budget with an independent dither.
        uint bin = 1u;
        if (bin < cutoff.x || (bin == cutoff.x && sscDither(pixel, slot) < asfloat(cutoff.y)))
            selected |= 1u << slot;
    }
    gShadeMask[pixel] = selected;

    uint pixelIndex = pixel.y * gFrameDim.x + pixel.x;
    uint bits = selected;
    while (bits != 0u)
    {
        uint slot = firstbitlow(bits);
        bits &= bits - 1u;
        uint index;
        InterlockedAdd(gWorklistState[0], 1u, index);
        if (index < gFrameDim.x * gFrameDim.y * gSlots)
            gWorklist[index] = (pixelIndex << 4) | slot;
    }
}
