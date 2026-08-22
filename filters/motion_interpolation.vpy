# ─────────────────────────────────────────────────────────────
# Glass Player – VapourSynth Motion Interpolation Filter
# Generates synthetic 60 FPS motion frames using optical flow (MVTools)
# ─────────────────────────────────────────────────────────────

import vapoursynth as vs
core = vs.core

# Input clip passed from mpv (video_in)
if 'video_in' in globals():
    clip = video_in
    
    # Target frame rate: 60 fps
    dst_fps = 60
    
    # Fast optical flow motion estimation via MVTools
    try:
        # Generate super-sampled clip for sub-pixel accuracy
        super_clip = core.mv.Super(clip, pel=2, sharp=1, rfilter=4)
        
        # Calculate backward and forward motion vectors (block size 16x16)
        bv = core.mv.Analyse(super_clip, isb=True, blksize=16, overlap=4, search=3)
        fv = core.mv.Analyse(super_clip, isb=False, blksize=16, overlap=4, search=3)
        
        # Synthesize interpolated flow frames
        interpolated = core.mv.FlowFPS(clip, super_clip, bv, fv, num=dst_fps, den=1, mask=2)
        interpolated.set_output()
    except Exception as e:
        # Fallback to source clip if MVTools plugin is not installed
        clip.set_output()
