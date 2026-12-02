"""Renders Resources/AppIcon.png (1024 px). Requires: pip install cairosvg pillow"""
import math, io, cairosvg
from PIL import Image, ImageFilter
cx=cy=512; R=200; W=86
def pt(a,r=R):
    t=math.radians(a); return (cx+r*math.cos(t), cy+r*math.sin(t))
a0,a1=-70,220   # 290° clockwise arc, gap at top-left
x0,y0=pt(a0); x1,y1=pt(a1)
arc=f"M{x0:.1f},{y0:.1f} A{R},{R} 0 1 1 {x1:.1f},{y1:.1f}"
# arrowhead at a1, pointing clockwise
t=math.radians(a1); tx,ty=-math.sin(t),math.cos(t); nx,ny=math.cos(t),math.sin(t)
bx,by=pt(a1); L=110; H=90
tip=(bx+tx*L,by+ty*L); p1=(bx+nx*H,by+ny*H); p2=(bx-nx*H,by-ny*H)
head=f"M{p1[0]:.1f},{p1[1]:.1f} L{tip[0]:.1f},{tip[1]:.1f} L{p2[0]:.1f},{p2[1]:.1f} Z"
def glyph(fill):
    return f'''<path d="{arc}" fill="none" stroke="{fill}" stroke-width="{W}" stroke-linecap="round"/>
<path d="{head}" fill="{fill}" stroke="{fill}" stroke-width="22" stroke-linejoin="round"/>
<circle cx="{cx}" cy="{cy}" r="74" fill="none" stroke="{fill}" stroke-width="44"/>'''
defs='''<defs>
 <linearGradient id="bg" gradientUnits="userSpaceOnUse" x1="0" y1="100" x2="0" y2="924"><stop offset="0" stop-color="#55B6FB"/><stop offset="1" stop-color="#2E74C0"/></linearGradient>
 <linearGradient id="w" gradientUnits="userSpaceOnUse" x1="0" y1="280" x2="0" y2="760"><stop offset="0" stop-color="#FFFFFF"/><stop offset="1" stop-color="#B4DBF4"/></linearGradient>
 <linearGradient id="rim" gradientUnits="userSpaceOnUse" x1="0" y1="100" x2="0" y2="924"><stop offset="0" stop-color="#9BEEFF"/><stop offset="1" stop-color="#4FA8F0" stop-opacity=".5"/></linearGradient>
</defs>'''
def svg(body): return f'<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">{defs}{body}</svg>'
def render(s): return Image.open(io.BytesIO(cairosvg.svg2png(bytestring=s.encode(),output_width=1024,output_height=1024))).convert("RGBA")
# continuous-corner squircle path (superellipse n=5)
pts=[]
for i in range(720):
    th=2*math.pi*i/720; c,s=math.cos(th),math.sin(th)
    n=5
    x=412*math.copysign(abs(c)**(2/n),c); y=412*math.copysign(abs(s)**(2/n),s)
    pts.append(f"{cx+x:.1f},{cy+y:.1f}")
sq="M"+" L".join(pts)+" Z"
plate=render(svg(f'<path d="{sq}" fill="url(#bg)"/><path d="{sq}" fill="none" stroke="url(#rim)" stroke-width="5"/>'))
pshadow=render(svg(f'<path d="{sq}" fill="#000" opacity=".35"/>')).filter(ImageFilter.GaussianBlur(18))
gshadow=render(svg(glyph("#0A3A75"))).filter(ImageFilter.GaussianBlur(14))
gl=render(svg(glyph("url(#w)")))
out=Image.new("RGBA",(1024,1024),(0,0,0,0))
out.alpha_composite(pshadow,(0,12))
out.alpha_composite(plate)
# glyph shadow only inside plate
gs=Image.new("RGBA",(1024,1024)); gs.alpha_composite(gshadow,(0,14))
r,g,b,a=gs.split(); a=a.point(lambda v:int(v*0.45)); gs.putalpha(a)
mask=plate.split()[3]
clip=Image.new("RGBA",(1024,1024)); clip.paste(gs,(0,0),mask)
out.alpha_composite(clip)
out.alpha_composite(gl)
import os
out.save(os.path.join(os.path.dirname(__file__), "..", "Resources", "AppIcon.png"))
