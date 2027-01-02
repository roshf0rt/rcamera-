#include <metal_stdlib>
using namespace metal;

inline float3 logC(float3 x) {
    return select(x*5.367655f+0.092809f,0.247190f*log10(max(x*5.555556f+0.052272f,0.00001f))+0.385537f,x>0.010591f);
}
inline float3 node(device const half4* a, device const half4* b, int i, float t) {
    return mix(float3(b[i].rgb),float3(a[i].rgb),t);
}
inline float3 printColor(device const half4* a, device const half4* b, float3 logv, float t) {
    float3 pos = saturate(logv)*64.0f;
    int3 lo = min(int3(pos),int3(63));
    float3 r = pos-float3(lo);
    int base = lo.x+65*lo.y+4225*lo.z;
    int3 s = int3(1,65,4225);
    if (r.x<r.y) {r.xy=r.yx;s.xy=s.yx;}
    if (r.y<r.z) {r.yz=r.zy;s.yz=s.zy;}
    if (r.x<r.y) {r.xy=r.yx;s.xy=s.yx;}
    return node(a,b,base,t)*(1-r.x)+node(a,b,base+s.x,t)*(r.x-r.y)
        + node(a,b,base+s.x+s.y,t)*(r.y-r.z)+node(a,b,base+4291,t)*r.z;
}
float noise(uint2 v) {
    uint n = v.x*1597334677u+v.y*3812015801u;
    n ^= n >> 16; n *= 0x7feb352du; n ^= n >> 15; n *= 0x846ca68bu; n ^= n >> 16;
    return float(n)/4294967295.0f - 0.5f;
}
kernel void grade(texture2d<half,access::read> src [[texture(0)]],
                  texture2d<half,access::write> dst [[texture(1)]],
                  device const half4* a [[buffer(0)]],device const half4* b [[buffer(1)]],
                  constant float *p [[buffer(2)]],uint2 xy [[thread_position_in_grid]]) {
    int2 dims = int2(src.get_width(),src.get_height());
    if (any(int2(xy)>=dims)) return;
    float3 lum = float3(.2126,.7152,.0722);
    float3 rgb = max(float3(src.read(xy).rgb),0.0f);
    if (p[12]>0.5f) {
        rgb = select(12.92f*rgb,1.055f*pow(rgb,float3(1.0/2.4))-0.055f,rgb>0.0031308f);
        dst.write(half4(half3(saturate(rgb)),1),xy); return;
    }
    float3 gain = exp2(float3(p[0])+float3(.45*p[5]+.15*p[6],-.3*p[6],-.45*p[5]+.15*p[6]));
    rgb *= gain;
    float y = dot(rgb,lum);
    float sh = 1-smoothstep(0.01f,0.28f,y);
    float hi = smoothstep(.18f,.95f,y);
    rgb *= exp2(sh*p[1]*1.6f+hi*p[2]*1.4f);
    rgb = max(mix(float3(dot(rgb,lum)),rgb,1+p[7]),0.0f);
    float scale = float(max(dims.x,dims.y))/1500.0f;
    if (p[10]>0.001f) {
        float glow = 0;
        for (int i=0;i<24;i++) {
            float angle = 2.399963f*i;
            int2 at = clamp(int2(xy)+int2(float2(cos(angle),sin(angle))*(1+i*.7f)*scale),int2(0),dims-1);
            glow += smoothstep(.55f,1.1f,dot(float3(src.read(uint2(at)).rgb)*gain,lum));
        }
        rgb += p[10]*float3(.23,.045,.009)*glow/24.0f*(1-hi);
    }
    float3 awg = float3(dot(rgb,float3(.631321,.270800,.097879)),
                         dot(rgb,float3(.036820,.793037,.170143)),
                         dot(rgb,float3(.017370,.148789,.833841)));
    float3 col = printColor(a,b,logC(awg*1.5f),.5f+.5f*p[8]);
    float3 neutral = select(12.92f*rgb,1.055f*pow(rgb,float3(1.0/2.4))-0.055f,rgb>0.0031308f);
    col = mix(saturate(neutral),col,p[13]);
    float pivot = p[4], k = 4*abs(p[3]);
    if (k>.0001f) {
        float3 edge = select(float3(pivot),float3(1-pivot),col>pivot);
        float3 d = (col-pivot)/edge;
        float3 curve = pivot + edge*atan(d*k)/atan(k);
        col += p[3]*(curve-col);
    }
    if (p[9]>0) {
        uint2 cell = uint2(float2(xy)/max(1.0f,p[11]*scale));
        col += (noise(cell)+noise(cell+uint2(9283,432)))*p[9]*.15f*(.3f+.7f*sin(3.141593f*saturate(dot(col,lum))));
    }
    dst.write(half4(half3(saturate(col)),1),xy);
}
