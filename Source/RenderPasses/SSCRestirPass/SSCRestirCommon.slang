/***************************************************************************
 # Copyright (c) 2015-26, NVIDIA CORPORATION. All rights reserved.
 **************************************************************************/
#pragma once

#include "Scene/SceneDefines.slangh"
#include "RenderPasses/SSCRestirPass/SSCRestirParams.slang"

import Scene.RaytracingInline;
import Scene.HitInfo;
import Scene.Shading;
import Utils.Sampling.SampleGenerator;
import Rendering.Lights.LightHelpers;
import Rendering.Lights.EmissiveLightSampler;
import Rendering.Lights.EmissiveUniformSampler;
import Utils.Math.MathHelpers;

bool sscLoadShadingData(PackedHitInfo packed, float3 rayOrigin, float3 rayDir, out ShadingData sd, out HitInfo hit)
{
    hit = HitInfo(packed);
    sd = (ShadingData)0;
    if (!hit.isValid())
        return false;

    VertexData v = {};
    uint materialID = 0;
#if SCENE_HAS_GEOMETRY_TYPE(GEOMETRY_TYPE_TRIANGLE_MESH)
    if (hit.getType() == HitType::Triangle)
    {
        TriangleHit triangleHit = hit.getTriangleHit();
        v = gScene.getVertexData(triangleHit);
        materialID = gScene.getMaterialID(triangleHit.instanceID);
    }
#endif
    sd = gScene.materials.prepareShadingData(v, materialID, -rayDir);
    return true;
}

bool sscHitPosition(PackedHitInfo packed, out float3 position, out float3 normal)
{
    position = 0;
    normal = float3(0, 1, 0);
    HitInfo hit = HitInfo(packed);
    if (!hit.isValid())
        return false;
#if SCENE_HAS_GEOMETRY_TYPE(GEOMETRY_TYPE_TRIANGLE_MESH)
    if (hit.getType() == HitType::Triangle)
    {
        VertexData v = gScene.getVertexData(hit.getTriangleHit());
        position = v.posW;
        normal = v.faceNormalW;
        return all(isfinite(position));
    }
#endif
    return false;
}

bool sscProjectPosition(float3 position, out uint2 pixel)
{
    float4 clip = mul(gScene.camera.data.viewProjMat, float4(position, 1.f));
    pixel = 0;
    if (clip.w <= 0.f)
        return false;
    float2 ndc = clip.xy / clip.w;
    float2 uv = float2(ndc.x * 0.5f + 0.5f, 0.5f - ndc.y * 0.5f);
    if (any(uv < 0.f) || any(uv >= 1.f))
        return false;
    pixel = uint2(uv * float2(gFrameDim));
    return all(pixel < gFrameDim);
}

Ray sscPrimaryRay(uint2 pixel, float2 jitter)
{
    // computeRayThinlensSubPixelRandom already adds the subpixel offset.
    // Passing pixel+jitter and then another 0.5 shifted every primary ray by
    // about half a pixel to a full pixel, which locked light-edge samples onto
    // the neighboring surface.
    return gScene.camera.computeRayThinlensSubPixelRandom(float2(pixel), gFrameDim, jitter, float2(0.5f));
}

bool sscTraceClosest(float3 origin, float3 direction, float tMax, out HitInfo hit, out float hitT)
{
    Ray ray;
    ray.origin = origin;
    ray.dir = normalize(direction);
    ray.tMin = 0.f;
    ray.tMax = tMax;
    SceneRayQuery<true> query;
    hit = query.traceRay(ray, hitT);
    return hit.isValid();
}

bool sscTraceShadow(float3 origin, float3 direction, float distance)
{
    Ray ray;
    ray.origin = origin;
    ray.dir = normalize(direction);
    ray.tMin = 0.f;
    ray.tMax = max(distance - gMinRayDistance, 0.f);
    SceneRayQuery<true> query;
    float hitT;
    HitInfo hit = query.traceRay(ray, hitT, RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH);
    return !hit.isValid();
}

float3 sscEvalDirect(ShadingData sd, IMaterialInstance mi, inout SampleGenerator sg)
{
    if (gUseAnalyticLights == 0u)
        return 0;
    uint lightCount = gScene.getLightCount();
    if (lightCount == 0u)
        return 0;

    uint lightIndex = min(uint(sampleNext1D(sg) * lightCount), lightCount - 1u);
    AnalyticLightSample ls;
    if (!sampleLight(sd.posW, gScene.getLight(lightIndex), sg, ls))
        return 0;

    uint lobeTypes = mi.getLobeTypes(sd);
    bool hasReflection = (lobeTypes & (uint)LobeType::Reflection) != 0u;
    bool hasTransmission = (lobeTypes & (uint)LobeType::Transmission) != 0u;
    float NdotL = dot(sd.getOrientedFaceNormal(), ls.dir);
    if ((NdotL <= 1e-4f && !hasTransmission) || (NdotL >= -1e-4f && !hasReflection))
        return 0;

    float3 origin = sd.computeRayOrigin(dot(sd.faceN, ls.dir) >= 0.f);
    if (!sscTraceShadow(origin, ls.dir, ls.distance))
        return 0;
    return mi.eval(sd, ls.dir, sg) * ls.Li * float(lightCount);
}

float3 sscEvalEmissive(ShadingData sd, IMaterialInstance mi, inout SampleGenerator sg)
{
    if (gUseEmissiveLights == 0u)
        return 0;

    uint lobeTypes = mi.getLobeTypes(sd);
    bool hasReflection = (lobeTypes & (uint)LobeType::Reflection) != 0u;
    bool hasTransmission = (lobeTypes & (uint)LobeType::Transmission) != 0u;
    bool upperHemisphere = hasReflection && !hasTransmission;

    EmissiveUniformSampler sampler;
    TriangleLightSample ls;
    if (!sampler.sampleLight(sd.posW, sd.getOrientedFaceNormal(), upperHemisphere, sg, ls))
        return 0;
    if (ls.pdf <= 0.f || !any(ls.Le > 0.f))
        return 0;

    float NdotL = dot(sd.getOrientedFaceNormal(), ls.dir);
    if ((NdotL <= 1e-4f && !hasTransmission) || (NdotL >= -1e-4f && !hasReflection))
        return 0;

    float3 origin = sd.computeRayOrigin(dot(sd.faceN, ls.dir) >= 0.f);
    if (!sscTraceShadow(origin, ls.dir, ls.distance))
        return 0;
    return mi.eval(sd, ls.dir, sg) * ls.Le / ls.pdf;
}

float sscLuminance(float3 c)
{
    return max(dot(c, float3(0.2126f, 0.7152f, 0.0722f)), 0.f);
}

bool sscHitFrontFacing(PackedHitInfo packed)
{
    float3 position, faceN;
    if (!sscHitPosition(packed, position, faceN))
        return false;
    float3 origin = gScene.camera.getPosition();
    float3 toCamera = origin - position;
    if (dot(toCamera, faceN) <= 0.f)
        return false;

    // Smooth normals on the bunny can face away from the camera even when the
    // geometric face is front-facing. Those hits make BSDF sampling fail and
    // leave a persistent black pixel.
    float3 viewDir = normalize(toCamera);
    ShadingData sd;
    HitInfo hit;
    if (!sscLoadShadingData(packed, origin, -viewDir, sd, hit))
        return false;
    return dot(sd.V, sd.frame.N) > 0.f;
}

struct SSCPathResult
{
    float3 radiance;
    float target;
    uint seed;
    uint pathLength;
    float3 reconnectPos;
    float3 reconnectNormal;
    float3 reconnectWi;
    float3 reconnectThroughput;
    uint reconnectInstance;
    uint reconnectPrim;
    float2 reconnectBary;
    float roughness;
    float metallic;
    float transmission;
    bool reconnectValid;
};

SSCPathResult sscTracePathFromHit(PackedHitInfo packed, uint seed, uint maxBounces, float3 missDir)
{
    SSCPathResult result = (SSCPathResult)0;
    result.seed = seed;
    SampleGenerator sg = SampleGenerator(uint2(seed, seed * 747796405u), seed);

    float3 origin = gScene.camera.getPosition();
    float3 position, normal;
    if (!sscHitPosition(packed, position, normal))
    {
        HitInfo missHit = HitInfo(packed);
        if (!missHit.isValid() && gUseEnvLight != 0u)
            result.radiance = gScene.envMap.eval(normalize(missDir));
        result.target = sscLuminance(result.radiance);
        return result;
    }

    float3 viewDir = normalize(origin - position);
    ShadingData sd;
    HitInfo hit;
    if (!sscLoadShadingData(packed, origin, -viewDir, sd, hit))
        return result;

    ExplicitLodTextureSampler lod = ExplicitLodTextureSampler(0.f);
    IMaterialInstance mi = gScene.materials.getMaterialInstance(sd, lod);
    BSDFProperties props = mi.getProperties(sd);
    result.roughness = props.roughness;
    result.metallic = props.specularReflectance.x; // approximate metalness cue from F0
    result.transmission = props.isTransmissive ? 1.f : 0.f;
    result.radiance = props.emission;

    float3 throughput = 1;
    float3 rayOrigin = sd.computeRayOrigin();
    float3 rayDir = 0;
    bool reconnectSet = false;

    // PathTracer maxDiffuseBounces=N allows N diffuse scatters after the primary
    // hit. Using maxBounces-1 left SSC one bounce short and darkened Cornell.
    uint extraBounces = maxBounces;
    for (uint bounce = 0u; bounce < extraBounces; ++bounce)
    {
        result.radiance += throughput * (sscEvalDirect(sd, mi, sg) + sscEvalEmissive(sd, mi, sg));

        BSDFSample bs = {};
        if (!mi.sample(sd, sg, bs, true))
            break;

        bool transmission = bs.isLobe((LobeType)LobeType::Transmission);
        rayOrigin = sd.computeRayOrigin(!transmission);
        rayDir = bs.wo;
        throughput *= bs.weight;
        if (!any(throughput > 0.f))
            break;

        HitInfo nextHit;
        float hitT;
        bool found = sscTraceClosest(rayOrigin, rayDir, 1e38f, nextHit, hitT);
        result.pathLength = bounce + 1u;
        if (!found)
        {
            if (gUseEnvLight != 0u)
                result.radiance += throughput * gScene.envMap.eval(rayDir);
            break;
        }

        PackedHitInfo nextPacked = nextHit.pack();
        float3 nextOrigin = rayOrigin;
        if (!sscLoadShadingData(nextPacked, nextOrigin, rayDir, sd, nextHit))
            break;
        mi = gScene.materials.getMaterialInstance(sd, lod);
        props = mi.getProperties(sd);
        // Direct emissive lighting is estimated with NEE; keep BSDF hits from double counting.
        if (gUseEmissiveLights == 0u)
            result.radiance += throughput * props.emission;

        if (!reconnectSet && props.roughness >= 0.2f)
        {
            result.reconnectValid = true;
            result.reconnectPos = sd.posW;
            result.reconnectNormal = sd.faceN;
            result.reconnectWi = -rayDir;
            result.reconnectThroughput = throughput;
            result.reconnectInstance = nextHit.getInstanceID().index;
            result.reconnectPrim = nextHit.getPrimitiveIndex();
            if (nextHit.getType() == HitType::Triangle)
                result.reconnectBary = nextHit.getTriangleHit().barycentrics;
            reconnectSet = true;
        }
    }

    result.target = sscLuminance(result.radiance);
    return result;
}

SSCReservoir sscMakeReservoir(SSCPathResult path, float confidence)
{
    SSCReservoir r = sscEmptyReservoir();
    r.radianceTarget = float4(path.radiance, path.target);
    // Primary-sample density is 1, so a newly traced canonical sample has UCW 1.
    // Target stays in radianceTarget.w and is used only by resampling.
    float ucw = 1.f;
    r.stats = float4(ucw, confidence, asfloat(path.seed), asfloat(kSSCReservoirValid));
    r.reconnectPosRough = float4(path.reconnectPos, path.roughness);
    r.reconnectNormalMetal = float4(path.reconnectNormal, path.metallic);
    r.reconnectWiTrans = float4(path.reconnectWi, path.transmission);
    r.reconnectThpInstance = float4(path.reconnectThroughput, asfloat(path.reconnectInstance));
    r.reconnectPrimBary = uint4(path.reconnectPrim, asuint(path.reconnectBary.x), asuint(path.reconnectBary.y), path.pathLength);
    if (!path.reconnectValid)
        r.reconnectPrimBary.x = kSSCInvalidID;
    return r;
}

bool sscShiftReplay(PackedHitInfo packed, uint seed, uint maxBounces, out float3 radiance, out float target)
{
    SSCPathResult path = sscTracePathFromHit(packed, seed, maxBounces, gScene.camera.data.cameraW);
    radiance = path.radiance;
    target = path.target;
    return all(isfinite(radiance)) && isfinite(target);
}

bool sscReplayShift(PackedHitInfo packed, SSCReservoir src, uint maxBounces, out float3 radiance, out float target, out float jacobian)
{
    jacobian = 1.f;
    radiance = 0;
    target = 0;
    if (!sscReservoirIsValid(src))
        return false;
    return sscShiftReplay(packed, asuint(src.stats.z), maxBounces, radiance, target);
}

bool sscShiftReconnect(PackedHitInfo packed, SSCReservoir src, out float3 radiance, out float target, out float jacobian)
{
    radiance = 0;
    target = 0;
    jacobian = 0;
    if (src.reconnectPrimBary.x == kSSCInvalidID)
        return false;

    float3 origin = gScene.camera.getPosition();
    float3 position, normal;
    if (!sscHitPosition(packed, position, normal))
        return false;

    ShadingData sd;
    HitInfo hit;
    float3 viewDir = normalize(origin - position);
    if (!sscLoadShadingData(packed, origin, -viewDir, sd, hit))
        return false;

    float3 reconnectPos = src.reconnectPosRough.xyz;
    float3 toReconnect = reconnectPos - sd.posW;
    float dist = length(toReconnect);
    if (dist <= gMinRayDistance)
        return false;
    float3 dir = toReconnect / dist;
    float3 shadowOrigin = sd.computeRayOrigin(dot(sd.faceN, dir) >= 0.f);
    if (!sscTraceShadow(shadowOrigin, dir, dist))
        return false;

    ExplicitLodTextureSampler lod = ExplicitLodTextureSampler(0.f);
    IMaterialInstance mi = gScene.materials.getMaterialInstance(sd, lod);
    SampleGenerator sg = SampleGenerator(uint2(asuint(src.stats.z), 1u), asuint(src.stats.z));
    float3 f = mi.eval(sd, dir, sg);
    float pdf = max(mi.evalPdf(sd, dir, true), 1e-6f);

    // Geometry term between the two surfaces.
    float3 n0 = sd.getOrientedFaceNormal();
    float3 n1 = src.reconnectNormalMetal.xyz;
    float cos0 = abs(dot(n0, dir));
    float cos1 = abs(dot(n1, -dir));
    jacobian = (cos0 * cos1) / max(dist * dist, 1e-6f);
    float3 suffix = src.radianceTarget.rgb; // fallback
    // Reconstruct a conservative reconnection contribution from stored throughput.
    float3 thp = src.reconnectThpInstance.xyz;
    radiance = f * src.reconnectThpInstance.xyz * jacobian / pdf;
    if (!any(isfinite(radiance)))
        radiance = 0;
    target = sscLuminance(radiance);
    return target > 0.f;
}

bool sscHybridShift(PackedHitInfo packed, SSCReservoir src, uint maxBounces, out float3 radiance, out float target, out float jacobian)
{
    jacobian = 1.f;
    float roughness = src.reconnectPosRough.w;
    if (roughness < 0.5f && src.reconnectPrimBary.x != kSSCInvalidID)
        return sscShiftReconnect(packed, src, radiance, target, jacobian);
    return sscShiftReplay(packed, asuint(src.stats.z), maxBounces, radiance, target);
}

void sscUpdateReservoir(inout SSCReservoir reservoir, float randomValue, float3 radiance, float target, float weight, float confidence)
{
    target = max(target, 0.f);
    weight = max(weight, 0.f);
    float newWeight = max(reservoir.stats.x, 0.f) * max(reservoir.radianceTarget.w, 0.f) + weight;
    // Store sumWeight in ucw * target form via stats.x as UCW after selection.
    float oldSum = reservoir.stats.y > 0.f ? reservoir.stats.x * max(reservoir.radianceTarget.w, 1e-8f) * reservoir.stats.y : 0.f;
    // Simpler RIS: keep running sum of resampling weights in stats.x as sumWeight until finalize.
    float sumWeight = reservoir.stats.x + weight;
    bool select = (sumWeight <= 0.f) ? false : (randomValue * sumWeight < weight || reservoir.stats.y <= 0.f);
    if (select)
    {
        reservoir.radianceTarget = float4(radiance, target);
        reservoir.stats.z = reservoir.stats.z; // seed preserved by caller when needed
        reservoir.stats.w = asfloat(kSSCReservoirValid);
    }
    reservoir.stats.x = sumWeight;
    reservoir.stats.y = min(reservoir.stats.y + confidence, gMaxConfidence);
}

void sscFinalizeReservoir(inout SSCReservoir reservoir)
{
    float target = max(reservoir.radianceTarget.w, 0.f);
    float sumWeight = max(reservoir.stats.x, 0.f);
    // Pairwise MIS already weights each input by confidence, so the selected
    // sample UCW is sumWeight / target. Dividing by M again darkens F*W.
    reservoir.stats.x = (target > 0.f) ? (sumWeight / target) : 0.f;
}

float sscPairwiseMIS(float c0, float t0, float c1, float t1, float jacobian)
{
    float num = c0 * max(t0, 0.f);
    float den = num + c1 * max(t1, 0.f) * max(jacobian, 0.f);
    return den > 0.f ? num / den : 0.f;
}
