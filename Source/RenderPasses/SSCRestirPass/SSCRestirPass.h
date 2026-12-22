/***************************************************************************
 # Copyright (c) 2015-26, NVIDIA CORPORATION. All rights reserved.
 **************************************************************************/
#pragma once
#include "Falcor.h"
#include "RenderGraph/RenderPass.h"
#include "Utils/Sampling/SampleGenerator.h"

using namespace Falcor;

class SSCRestirPass : public RenderPass
{
public:
    FALCOR_PLUGIN_CLASS(SSCRestirPass, "SSCRestirPass", "SSC-ReSTIR V1: stable surface sample cache with spatiotemporal path resampling.");

    static ref<SSCRestirPass> create(ref<Device> pDevice, const Properties& props) { return make_ref<SSCRestirPass>(pDevice, props); }

    SSCRestirPass(ref<Device> pDevice, const Properties& props);

    Properties getProperties() const override;
    RenderPassReflection reflect(const CompileData& compileData) override;
    void compile(RenderContext* pRenderContext, const CompileData& compileData) override;
    void execute(RenderContext* pRenderContext, const RenderData& renderData) override;
    void renderUI(Gui::Widgets& widget) override;
    void setScene(RenderContext* pRenderContext, const ref<Scene>& pScene) override;

private:
    struct Cache
    {
        ref<Texture> mask;
        ref<Texture> firstHit;
        ref<Texture> radiance;
        ref<Buffer> reservoir;
    };

    void parseProperties(const Properties& props);
    void recreatePrograms();
    void prepareResources(const uint2& frameDim);
    void bindConstants(const ShaderVar& var, const uint2& frameDim);
    void bindScene(RenderContext* pRenderContext, const ShaderVar& var, bool raytracing);
    ref<ComputePass> createPass(const std::string& filename);
    void resetHistory(bool hard);

    ref<Scene> mpScene;
    ref<SampleGenerator> mpSampleGenerator;

    Cache mCache[2];
    uint32_t mParity = 0;
    uint2 mFrameDim = {0, 0};

    ref<Texture> mpOwner;
    ref<Texture> mpDepthMin;
    ref<Texture> mpDepthMax;
    ref<Texture> mpDepthSlope;
    ref<Texture> mpAnalysis;
    ref<Texture> mpGeometryRisk;
    ref<Texture> mpNewVisible;
    ref<Texture> mpHistogram;
    ref<Texture> mpThreshold;
    ref<Texture> mpShadeMask;
    ref<Buffer> mpWorklist;
    ref<Buffer> mpWorklistState;
    ref<Buffer> mpReservoirScratch;
    ref<Buffer> mpReservoirDonor;
    ref<Texture> mpRadianceScratch;

    ref<ComputePass> mpReproject;
    ref<ComputePass> mpReprojectCopy;
    ref<ComputePass> mpPrimaryDepth;
    ref<ComputePass> mpPrimarySlope;
    ref<ComputePass> mpPrimaryAnalysis;
    ref<ComputePass> mpFirstHit;
    ref<ComputePass> mpShadeHistogramPass;
    ref<ComputePass> mpShadeThresholdPass;
    ref<ComputePass> mpShadeMaskPass;
    ref<ComputePass> mpPhaseA;
    ref<ComputePass> mpSpatial;
    ref<ComputePass> mpReplay;
    ref<ComputePass> mpResolve;

    uint32_t mSlots = 12;
    float mTargetDensity = 4.f;
    float mDensityTolerance = 1.f;
    float mShadingRate = 0.70f;
    float mVisibilityEpsilon = 1e-3f;
    float mEdgeEpsilon = 5e-3f;
    float mMaxSampleHistory = 0.f;
    uint32_t mBaselineSize = 3;
    uint32_t mSpatialSamples = 4;
    uint32_t mAdaptiveSpatialSamples = 2;
    uint32_t mAdaptiveMaxProbes = 8;
    uint32_t mMaxBounces = 4;
    uint32_t mTracingMode = 2;
    uint32_t mSpatialMode = 2;
    bool mMaterialFeedback = true;
    uint32_t mSampleIndex = 0;
    uint32_t mRngSeed = 0;
    bool mHistoryValid = false;
    bool mHardReset = true;
    bool mRadianceReset = false;
    bool mReservoirReset = false;
    bool mOptionsChanged = false;
};
