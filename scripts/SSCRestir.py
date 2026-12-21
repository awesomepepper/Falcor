from falcor import *

def render_graph_SSCRestir():
    g = RenderGraph("SSCRestir")
    SSCRestirPass = createPass("SSCRestirPass", {
        "slots": 12,
        "targetDensity": 4.0,
        "shadingRate": 0.70,
        "maxBounces": 4,
        "materialFeedback": True,
    })
    g.addPass(SSCRestirPass, "SSCRestirPass")
    ToneMapper = createPass("ToneMapper", {"autoExposure": False, "exposureCompensation": 0.0})
    g.addPass(ToneMapper, "ToneMapper")
    g.addEdge("SSCRestirPass.color", "ToneMapper.src")
    g.markOutput("ToneMapper.dst")
    return g

SSCRestir = render_graph_SSCRestir()
try:
    m.addGraph(SSCRestir)
except NameError:
    None
