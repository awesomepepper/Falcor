/***************************************************************************
 # Copyright (c) 2015-26, NVIDIA CORPORATION. All rights reserved.
 **************************************************************************/
#include "SSCRestirPass.h"
#include "RenderGraph/RenderPassHelpers.h"
#include "RenderGraph/RenderPassStandardFlags.h"
#include <algorithm>

extern "C" FALCOR_API_EXPORT void registerPlugin(Falcor::PluginRegistry& registry)
{
    registry.registerClass<RenderPass, SSCRestirPass>();
}

namespace
{
const char kOutputColor[] = "color";
const ChannelList kOutputChannels = {
    {kOutputColor, "gOutput", "Resolved SSC-ReSTIR color", false, ResourceFormat::RGBA32Float},
};

const ResourceBindFlags kUavSrv = ResourceBindFlags::ShaderResource | ResourceBindFlags::UnorderedAccess;

ref<Texture> createTex2D(Device* pDevice, uint32_t w, uint32_t h, ResourceFormat format)
{
    return pDevice->createTexture2D(w, h, format, 1, 1, nullptr, kUavSrv);
}

ref<Texture> createTex2DArray(Device* pDevice, uint32_t w, uint32_t h, uint32_t arraySize, ResourceFormat format)
{
    return pDevice->createTexture2D(w, h, format, arraySize, 1, nullptr, kUavSrv);
}
} // namespace

SSCRestirPass::SSCRestirPass(ref<Device> pDevice, const Properties& props) : RenderPass(pDevice)
{
    parseProperties(props);
    mpSampleGenerator = SampleGenerator::create(mpDevice, SAMPLE_GENERATOR_UNIFORM);
}

void SSCRestirPass::parseProperties(const Properties& props)
{
    for (const auto& [key, value] : props)
    {
        if (key == "slots") mSlots = std::clamp((uint32_t)value, 1u, 16u);
        else if (key == "targetDensity") mTargetDensity = value;
        else if (key == "densityTolerance") mDensityTolerance = value;
        else if (key == "shadingRate") mShadingRate = value;
        else if (key == "visibilityEpsilon") mVisibilityEpsilon = value;
        else if (key == "edgeEpsilon") mEdgeEpsilon = value;
        else if (key == "maxSampleHistory") mMaxSampleHistory = value;
        else if (key == "baselineSize") mBaselineSize = std::clamp((uint32_t)value, 1u, 16u);
        else if (key == "spatialSamples") mSpatialSamples = std::clamp((uint32_t)value, 0u, 16u);
        else if (key == "adaptiveSpatialSamples") mAdaptiveSpatialSamples = value;
        else if (key == "adaptiveMaxProbes") mAdaptiveMaxProbes = value;
        else if (key == "maxBounces") mMaxBounces = std::clamp((uint32_t)value, 2u, 64u);
        else if (key == "materialFeedback") mMaterialFeedback = value;
        else logWarning("Unknown property '{}' in SSCRestirPass.", key);
    }
    mAdaptiveSpatialSamples = std::min(mAdaptiveSpatialSamples, mSpatialSamples);
    mAdaptiveMaxProbes = std::max(mAdaptiveMaxProbes, mAdaptiveSpatialSamples);
}

Properties SSCRestirPass::getProperties() const
{
    Properties props;
    props["slots"] = mSlots;
    props["targetDensity"] = mTargetDensity;
    props["densityTolerance"] = mDensityTolerance;
    props["shadingRate"] = mShadingRate;
    props["visibilityEpsilon"] = mVisibilityEpsilon;
    props["edgeEpsilon"] = mEdgeEpsilon;
    props["maxSampleHistory"] = mMaxSampleHistory;
    props["baselineSize"] = mBaselineSize;
    props["spatialSamples"] = mSpatialSamples;
    props["adaptiveSpatialSamples"] = mAdaptiveSpatialSamples;
    props["adaptiveMaxProbes"] = mAdaptiveMaxProbes;
    props["maxBounces"] = mMaxBounces;
    props["materialFeedback"] = mMaterialFeedback;
    return props;
}

RenderPassReflection SSCRestirPass::reflect(const CompileData& compileData)
{
    RenderPassReflection reflector;
    addRenderPassOutputs(reflector, kOutputChannels);
    return reflector;
}

void SSCRestirPass::compile(RenderContext* pRenderContext, const CompileData& compileData)
{
    prepareResources(compileData.defaultTexDims);
}

ref<ComputePass> SSCRestirPass::createPass(const std::string& filename)
{
    ProgramDesc desc;
    mpScene->getShaderModules(desc.shaderModules);
    desc.addShaderLibrary(filename).csEntry("main");
    desc.addTypeConformances(mpScene->getTypeConformances());
    DefineList defines;
    defines.add(mpScene->getSceneDefines());
    defines.add(mpScene->getHitInfo().getDefines());
    defines.add(mpSampleGenerator->getDefines());
    return ComputePass::create(mpDevice, desc, defines, true);
}

void SSCRestirPass::recreatePrograms()
{
    if (!mpScene)
        return;
    mpReproject = createPass("RenderPasses/SSCRestirPass/Reproject.cs.slang");
    mpReprojectCopy = createPass("RenderPasses/SSCRestirPass/ReprojectCopy.cs.slang");
    mpPrimaryDepth = createPass("RenderPasses/SSCRestirPass/PrimaryDepth.cs.slang");
    mpPrimarySlope = createPass("RenderPasses/SSCRestirPass/PrimarySlope.cs.slang");
    mpPrimaryAnalysis = createPass("RenderPasses/SSCRestirPass/PrimaryAnalysis.cs.slang");
    mpFirstHit = createPass("RenderPasses/SSCRestirPass/FirstHit.cs.slang");
    mpShadeHistogramPass = createPass("RenderPasses/SSCRestirPass/ShadeHistogram.cs.slang");
    mpShadeThresholdPass = createPass("RenderPasses/SSCRestirPass/ShadeThreshold.cs.slang");
    mpShadeMaskPass = createPass("RenderPasses/SSCRestirPass/ShadeMask.cs.slang");
    mpPhaseA = createPass("RenderPasses/SSCRestirPass/RestirPhaseA.cs.slang");
    mpSpatial = createPass("RenderPasses/SSCRestirPass/RestirSpatial.cs.slang");
    mpReplay = createPass("RenderPasses/SSCRestirPass/RestirReplay.cs.slang");
    mpResolve = createPass("RenderPasses/SSCRestirPass/Resolve.cs.slang");
}

void SSCRestirPass::prepareResources(const uint2& frameDim)
{
    if (frameDim.x == 0 || frameDim.y == 0)
        return;
    if (all(mFrameDim == frameDim) && mCache[0].mask)
        return;

    mFrameDim = frameDim;
    const uint32_t reservoirCount = frameDim.x * frameDim.y * mSlots;
    const ResourceFormat hitFormat = mpScene ? mpScene->getHitInfo().getFormat() : ResourceFormat::RGBA32Uint;

    for (uint32_t i = 0; i < 2; ++i)
    {
        mCache[i].mask = createTex2D(mpDevice.get(), frameDim.x, frameDim.y, ResourceFormat::R32Uint);
        mCache[i].firstHit = createTex2DArray(mpDevice.get(), frameDim.x, frameDim.y, mSlots, hitFormat);
        mCache[i].radiance = createTex2DArray(mpDevice.get(), frameDim.x, frameDim.y, mSlots, ResourceFormat::RGBA32Float);
        mCache[i].reservoir = mpDevice->createStructuredBuffer(sizeof(float) * 28, reservoirCount, kUavSrv);
    }

    mpOwner = createTex2DArray(mpDevice.get(), frameDim.x, frameDim.y, mSlots, ResourceFormat::R32Uint);
    mpDepthMin = createTex2D(mpDevice.get(), frameDim.x, frameDim.y, ResourceFormat::R32Uint);
    mpDepthMax = createTex2D(mpDevice.get(), frameDim.x, frameDim.y, ResourceFormat::R32Uint);
    mpDepthSlope = createTex2D(mpDevice.get(), frameDim.x, frameDim.y, ResourceFormat::R32Uint);
    mpAnalysis = createTex2D(mpDevice.get(), frameDim.x, frameDim.y, ResourceFormat::RG32Uint);
    mpGeometryRisk = createTex2D(mpDevice.get(), frameDim.x, frameDim.y, ResourceFormat::R32Uint);
    mpNewVisible = createTex2D(mpDevice.get(), frameDim.x, frameDim.y, ResourceFormat::R32Uint);
    mpHistogram = createTex2D(mpDevice.get(), 15, 1, ResourceFormat::R32Uint);
    mpThreshold = createTex2D(mpDevice.get(), 1, 1, ResourceFormat::RGBA32Uint);
    mpShadeMask = createTex2D(mpDevice.get(), frameDim.x, frameDim.y, ResourceFormat::R32Uint);
    mpWorklist = mpDevice->createStructuredBuffer(sizeof(uint32_t), reservoirCount, kUavSrv);
    mpWorklistState = mpDevice->createStructuredBuffer(sizeof(uint32_t), 1, kUavSrv);
    mpReservoirScratch = mpDevice->createStructuredBuffer(sizeof(float) * 28, reservoirCount, kUavSrv);
    mpReservoirDonor = mpDevice->createStructuredBuffer(sizeof(float) * 28, reservoirCount, kUavSrv);
    mpRadianceScratch = createTex2DArray(mpDevice.get(), frameDim.x, frameDim.y, mSlots, ResourceFormat::RGBA32Float);
    resetHistory(true);
}

void SSCRestirPass::resetHistory(bool hard)
{
    mHistoryValid = false;
    mHardReset = hard;
    mSampleIndex = 0;
}

void SSCRestirPass::bindConstants(const ShaderVar& var, const uint2& frameDim)
{
    var["SSCConstants"]["gFrameDim"] = frameDim;
    var["SSCConstants"]["gSlots"] = mSlots;
    var["SSCConstants"]["gSampleIndex"] = mSampleIndex;
    var["SSCConstants"]["gRngSeed"] = mRngSeed;
    var["SSCConstants"]["gHistoryValid"] = mHistoryValid ? 1u : 0u;
    var["SSCConstants"]["gResetRefresh"] = (mRadianceReset || mHardReset) ? 1u : 0u;
    var["SSCConstants"]["gTracingMode"] = mTracingMode;
    var["SSCConstants"]["gBaselineSize"] = mBaselineSize;
    var["SSCConstants"]["gSpatialSamples"] = mSpatialSamples;
    var["SSCConstants"]["gAdaptiveSpatialSamples"] = mAdaptiveSpatialSamples;
    var["SSCConstants"]["gAdaptiveMaxProbes"] = mAdaptiveMaxProbes;
    var["SSCConstants"]["gMaxBounces"] = mMaxBounces;
    var["SSCConstants"]["gMaterialFeedback"] = mMaterialFeedback ? 1u : 0u;
    var["SSCConstants"]["gSpatialMode"] = mSpatialMode;
    var["SSCConstants"]["gUseAnalyticLights"] = mpScene && mpScene->useAnalyticLights() ? 1u : 0u;
    var["SSCConstants"]["gUseEmissiveLights"] = mpScene && mpScene->useEmissiveLights() ? 1u : 0u;
    var["SSCConstants"]["gUseEnvLight"] = mpScene && mpScene->useEnvLight() ? 1u : 0u;
    var["SSCConstants"]["gTargetDensity"] = mTargetDensity;
    var["SSCConstants"]["gDensityTolerance"] = mDensityTolerance;
    var["SSCConstants"]["gShadingRate"] = mShadingRate;
    var["SSCConstants"]["gVisibilityEpsilon"] = mVisibilityEpsilon;
    var["SSCConstants"]["gEdgeEpsilon"] = mEdgeEpsilon;
    var["SSCConstants"]["gMaxSampleHistory"] = mMaxSampleHistory;
    var["SSCConstants"]["gMinRayDistance"] = 1e-3f;
    var["SSCConstants"]["gMaxConfidence"] = 64.f;
}

void SSCRestirPass::bindScene(RenderContext* pRenderContext, const ShaderVar& var, bool raytracing)
{
    if (!var.hasMember("gScene"))
        return;
    if (raytracing)
        mpScene->bindShaderDataForRaytracing(pRenderContext, var["gScene"]);
    else
        mpScene->bindShaderData(var["gScene"]);
}

void SSCRestirPass::execute(RenderContext* pRenderContext, const RenderData& renderData)
{
    auto& dict = renderData.getDictionary();
    if (mOptionsChanged)
    {
        auto flags = dict.getValue(kRenderPassRefreshFlags, RenderPassRefreshFlags::None);
        dict[kRenderPassRefreshFlags] = flags | RenderPassRefreshFlags::RenderOptionsChanged;
        mOptionsChanged = false;
    }

    const auto pOutput = renderData.getTexture(kOutputColor);
    if (!mpScene)
    {
        pRenderContext->clearTexture(pOutput.get());
        return;
    }

    const uint2 frameDim = renderData.getDefaultTextureDims();
    prepareResources(frameDim);
    if (!mpReproject)
        recreatePrograms();

    const auto updates = mpScene->getUpdates();
    if (is_set(updates, IScene::UpdateFlags::GeometryChanged) || is_set(updates, IScene::UpdateFlags::SceneDefinesChanged))
        resetHistory(true);
    else if (is_set(updates, IScene::UpdateFlags::LightIntensityChanged) ||
             is_set(updates, IScene::UpdateFlags::LightPropertiesChanged) || is_set(updates, IScene::UpdateFlags::EnvMapChanged) ||
             is_set(updates, IScene::UpdateFlags::EmissiveMaterialsChanged))
    {
        // Lighting changes keep reservoirs. Unrefreshed samples re-evaluate current F.
        mRadianceReset = true;
    }
    else if (is_set(updates, IScene::UpdateFlags::MaterialsChanged))
    {
        mRadianceReset = true;
        mReservoirReset = true;
    }
    else if (is_set(updates, IScene::UpdateFlags::GeometryMoved) || is_set(updates, IScene::UpdateFlags::MeshesChanged))
        mReservoirReset = true;

    if (mpScene->getRenderSettings().useEmissiveLights)
        mpScene->getLightCollection(pRenderContext);

    Cache& src = mCache[mParity];
    Cache& dst = mCache[mParity ^ 1];

    pRenderContext->clearUAV(mpOwner->getUAV().get(), uint4(0));
    if (mHardReset)
    {
        pRenderContext->clearUAV(dst.mask->getUAV().get(), uint4(0));
        pRenderContext->clearUAV(dst.firstHit->getUAV().get(), uint4(0));
        pRenderContext->clearUAV(dst.radiance->getUAV().get(), float4(0));
        mHistoryValid = false;
    }

    auto bindPass = [&](const ref<ComputePass>& pass, bool raytracing) {
        auto var = pass->getRootVar();
        bindConstants(var, frameDim);
        bindScene(pRenderContext, var, raytracing);
        return var;
    };

    if (mHistoryValid)
    {
        auto var = bindPass(mpReproject, false);
        var["gSrcMask"] = src.mask;
        var["gSrcFirstHit"] = src.firstHit;
        var["gSrcRadiance"] = src.radiance;
        var["gSrcReservoir"] = src.reservoir;
        var["gOwner"] = mpOwner;
        mpReproject->execute(pRenderContext, frameDim.x, frameDim.y);
    }

    {
        auto var = bindPass(mpReprojectCopy, false);
        var["gSrcMask"] = src.mask;
        var["gSrcFirstHit"] = src.firstHit;
        var["gSrcRadiance"] = src.radiance;
        var["gSrcReservoir"] = src.reservoir;
        var["gDstMask"] = dst.mask;
        var["gDstFirstHit"] = dst.firstHit;
        var["gDstRadiance"] = dst.radiance;
        var["gDstReservoir"] = dst.reservoir;
        var["gOwner"] = mpOwner;
        mpReprojectCopy->execute(pRenderContext, frameDim.x, frameDim.y);
    }
    mParity ^= 1;
    Cache& cur = mCache[mParity];

    if (mReservoirReset)
        pRenderContext->clearUAV(cur.reservoir->getUAV().get(), uint4(0));
    if (mRadianceReset)
        pRenderContext->clearUAV(cur.radiance->getUAV().get(), float4(0));

    pRenderContext->clearUAV(mpDepthMin->getUAV().get(), uint4(0xffffffffu));
    pRenderContext->clearUAV(mpDepthMax->getUAV().get(), uint4(0));
    pRenderContext->clearUAV(mpDepthSlope->getUAV().get(), uint4(0));
    pRenderContext->clearUAV(mpHistogram->getUAV().get(), uint4(0));
    pRenderContext->clearUAV(mpWorklistState->getUAV().get(), uint4(0));

    {
        auto var = bindPass(mpPrimaryDepth, false);
        var["gMask"] = cur.mask;
        var["gFirstHit"] = cur.firstHit;
        var["gDepthMin"] = mpDepthMin;
        var["gDepthMax"] = mpDepthMax;
        mpPrimaryDepth->execute(pRenderContext, frameDim.x, frameDim.y, mSlots);
    }
    {
        auto var = bindPass(mpPrimarySlope, false);
        var["gMask"] = cur.mask;
        var["gFirstHit"] = cur.firstHit;
        var["gDepthMin"] = mpDepthMin;
        var["gDepthSlope"] = mpDepthSlope;
        mpPrimarySlope->execute(pRenderContext, frameDim.x, frameDim.y, mSlots);
    }
    {
        auto var = bindPass(mpPrimaryAnalysis, false);
        var["gMask"] = cur.mask;
        var["gDepthMin"] = mpDepthMin;
        var["gDepthMax"] = mpDepthMax;
        var["gDepthSlope"] = mpDepthSlope;
        var["gAnalysis"] = mpAnalysis;
        var["gGeometryRisk"] = mpGeometryRisk;
        mpPrimaryAnalysis->execute(pRenderContext, frameDim.x, frameDim.y);
    }
    {
        auto var = bindPass(mpFirstHit, true);
        var["gMask"] = cur.mask;
        var["gFirstHit"] = cur.firstHit;
        var["gRadiance"] = cur.radiance;
        var["gReservoir"] = cur.reservoir;
        var["gAnalysis"] = mpAnalysis;
        var["gNewVisible"] = mpNewVisible;
        mpFirstHit->execute(pRenderContext, frameDim.x, frameDim.y);
    }
    {
        auto var = bindPass(mpShadeHistogramPass, false);
        var["gMask"] = cur.mask;
        var["gRadiance"] = cur.radiance;
        var["gReservoir"] = cur.reservoir;
        var["gGeometryRisk"] = mpGeometryRisk;
        var["gNewVisible"] = mpNewVisible;
        var["gHistogram"] = mpHistogram;
        mpShadeHistogramPass->execute(pRenderContext, frameDim.x, frameDim.y);
    }
    {
        auto var = bindPass(mpShadeThresholdPass, false);
        var["gHistogram"] = mpHistogram;
        var["gThreshold"] = mpThreshold;
        mpShadeThresholdPass->execute(pRenderContext, 1, 1);
    }
    {
        auto var = bindPass(mpShadeMaskPass, false);
        var["gMask"] = cur.mask;
        var["gRadiance"] = cur.radiance;
        var["gReservoir"] = cur.reservoir;
        var["gGeometryRisk"] = mpGeometryRisk;
        var["gNewVisible"] = mpNewVisible;
        var["gThreshold"] = mpThreshold;
        var["gShadeMask"] = mpShadeMask;
        var["gWorklist"] = mpWorklist;
        var["gWorklistState"] = mpWorklistState;
        mpShadeMaskPass->execute(pRenderContext, frameDim.x, frameDim.y);
    }

    const uint32_t workThreads = frameDim.x * frameDim.y * mSlots;
    {
        auto var = bindPass(mpPhaseA, true);
        var["gMask"] = cur.mask;
        var["gFirstHit"] = cur.firstHit;
        var["gRadiance"] = cur.radiance;
        var["gNewVisible"] = mpNewVisible;
        var["gReservoirIn"] = cur.reservoir;
        var["gReservoirOut"] = mpReservoirScratch;
        var["gWorklist"] = mpWorklist;
        var["gWorklistState"] = mpWorklistState;
        mpPhaseA->execute(pRenderContext, workThreads, 1);
    }
    {
        auto var = bindPass(mpSpatial, true);
        var["gMask"] = cur.mask;
        var["gFirstHit"] = cur.firstHit;
        var["gRadianceIn"] = cur.radiance;
        var["gRadiance"] = mpRadianceScratch;
        var["gShadeMask"] = mpShadeMask;
        var["gNewVisible"] = mpNewVisible;
        var["gReservoirIn"] = mpReservoirScratch;
        var["gReservoirDonor"] = mpReservoirDonor;
        var["gReservoirOut"] = cur.reservoir;
        var["gWorklist"] = mpWorklist;
        var["gWorklistState"] = mpWorklistState;
        pRenderContext->copyResource(mpReservoirDonor.get(), cur.reservoir.get());
        pRenderContext->copyResource(mpRadianceScratch.get(), cur.radiance.get());
        mpSpatial->execute(pRenderContext, workThreads, 1);
        pRenderContext->copyResource(cur.radiance.get(), mpRadianceScratch.get());
    }
    {
        auto var = bindPass(mpReplay, true);
        var["gMask"] = cur.mask;
        var["gFirstHit"] = cur.firstHit;
        var["gRadiance"] = cur.radiance;
        var["gShadeMask"] = mpShadeMask;
        var["gReservoir"] = cur.reservoir;
        mpReplay->execute(pRenderContext, frameDim.x, frameDim.y);
    }
    {
        auto var = bindPass(mpResolve, false);
        var["gMask"] = cur.mask;
        var["gFirstHit"] = cur.firstHit;
        var["gRadiance"] = cur.radiance;
        var["gOutput"] = pOutput;
        mpResolve->execute(pRenderContext, frameDim.x, frameDim.y);
    }

    mHistoryValid = true;
    mHardReset = false;
    mRadianceReset = false;
    mReservoirReset = false;
    ++mSampleIndex;
}

void SSCRestirPass::renderUI(Gui::Widgets& widget)
{
    bool dirty = false;
    dirty |= widget.var("Slots", mSlots, 1u, 16u);
    dirty |= widget.var("Target density", mTargetDensity, 1.f, 16.f);
    dirty |= widget.var("Density tolerance", mDensityTolerance, 0.f, 8.f);
    dirty |= widget.var("Shading rate", mShadingRate, 0.f, 16.f);
    dirty |= widget.var("Baseline size", mBaselineSize, 1u, 16u);
    dirty |= widget.var("Max bounces", mMaxBounces, 2u, 16u);
    dirty |= widget.checkbox("Material feedback", mMaterialFeedback);
    if (widget.button("Reset history"))
        resetHistory(true);
    if (dirty)
    {
        mOptionsChanged = true;
        mCache[0].mask = nullptr;
        recreatePrograms();
    }
}

void SSCRestirPass::setScene(RenderContext* pRenderContext, const ref<Scene>& pScene)
{
    mpScene = pScene;
    mCache[0].mask = nullptr;
    mpReproject = nullptr;
    resetHistory(true);
    if (mpScene)
        recreatePrograms();
}
