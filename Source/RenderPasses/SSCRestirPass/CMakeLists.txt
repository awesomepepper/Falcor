add_plugin(SSCRestirPass)

target_sources(SSCRestirPass PRIVATE
    SSCRestirPass.cpp
    SSCRestirPass.h
    SSCRestirParams.slang
    SSCRestirCommon.slang
    Reproject.cs.slang
    ReprojectCopy.cs.slang
    PrimaryDepth.cs.slang
    PrimarySlope.cs.slang
    PrimaryAnalysis.cs.slang
    FirstHit.cs.slang
    ShadeHistogram.cs.slang
    ShadeThreshold.cs.slang
    ShadeMask.cs.slang
    RestirPhaseA.cs.slang
    RestirSpatial.cs.slang
    RestirReplay.cs.slang
    Resolve.cs.slang
)

target_copy_shaders(SSCRestirPass RenderPasses/SSCRestirPass)

target_source_group(SSCRestirPass "RenderPasses")
