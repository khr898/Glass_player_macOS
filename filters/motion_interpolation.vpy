# ─────────────────────────────────────────────────────────────
# Glass Player – VapourSynth Motion Interpolation Filter
# Generates synthetic high-framerate motion frames
# ─────────────────────────────────────────────────────────────

import vapoursynth as vs
core = vs.core

# Input clip passed from mpv (video_in)
if 'video_in' in globals():
    clip = video_in
    dst_fps = 60
    
    # 1. Optical flow motion vector estimation via MVTools (if available)
    if hasattr(core, 'mv'):
        try:
            super_clip = core.mv.Super(clip, pel=2, sharp=1, rfilter=4)
            bv = core.mv.Analyse(super_clip, isb=True, blksize=16, overlap=4, search=3)
            fv = core.mv.Analyse(super_clip, isb=False, blksize=16, overlap=4, search=3)
            interpolated = core.mv.FlowFPS(clip, super_clip, bv, fv, num=dst_fps, den=1, mask=2)
            interpolated.set_output()
        except Exception:
            # Fallback to temporal frame synthesis
            c1 = clip
            c2 = clip[1:] + clip[-1]
            blended = core.std.Merge(c1, c2, weight=0.5)
            doubled = core.std.Interleave([c1, blended])
            doubled.set_output()
    else:
        # 2. Native core temporal frame synthesis (Doubles frame rate with motion-blended frames)
        c1 = clip
        c2 = clip[1:] + clip[-1]
        blended = core.std.Merge(c1, c2, weight=0.5)
        doubled = core.std.Interleave([c1, blended])
        doubled.set_output()
