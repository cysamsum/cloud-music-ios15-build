#include "EqualizerDSP.h"
#include <stdlib.h>
#include <math.h>
#include <string.h>

struct CMEQState {
    double rate, b[10][3], a[10][2], z[8][10][2];
    unsigned channels, activeMask;
    bool enabled, bypass;
    float gain;
};
static const double frequencies[10] = {32,64,125,250,500,1000,2000,4000,8000,16000};
static float clampDB(float value) { return isfinite(value) ? fmaxf(-12, fminf(12,value)) : 0; }
CMEQState *CMEQCreate(double rate, unsigned channels) {
    if (!isfinite(rate) || rate < 8000 || rate > 384000 || !channels || channels > 8) return NULL;
    CMEQState *s = calloc(1,sizeof(*s));
    if (s) { s->rate=rate; s->channels=channels; float zero[10]={0}; CMEQConfigure(s,false,zero,0); }
    return s;
}
void CMEQDestroy(CMEQState *s) { free(s); }
void CMEQConfigure(CMEQState *s, bool enabled, const float bands[10], float gainDB) {
    if (!s) return;
    bool hasBands=false; s->activeMask=0;
    double boost=0;
    for (unsigned i=0;i<10;i++) {
        double db=enabled ? clampDB(bands[i]) : 0;
        if (frequencies[i] >= s->rate*0.48) db=0;
        if (fabs(db)>0.0001) { hasBands=true; s->activeMask |= 1u<<i; }
        double A=pow(10,db/40), w=2*M_PI*fmin(frequencies[i],s->rate*0.48)/s->rate;
        double alpha=sin(w)/(2*1.41421356237), a0=1+alpha/A;
        s->b[i][0]=(1+alpha*A)/a0; s->b[i][1]=-2*cos(w)/a0; s->b[i][2]=(1-alpha*A)/a0;
        s->a[i][0]=-2*cos(w)/a0; s->a[i][1]=(1-alpha/A)/a0;
    }
    // Measure the cascade response and reserve headroom for boosted bands.
    // This runs only when sliders change, never for every individual sample.
    if (enabled) for (unsigned n=0;n<256;n++) {
        double w=2*M_PI*20*pow((s->rate/2)/20,n/255.0)/s->rate, c=cos(w), si=sin(w), c2=cos(2*w), si2=sin(2*w), magnitude=1;
        for (unsigned i=0;i<10;i++) {
            double nr=s->b[i][0]+s->b[i][1]*c+s->b[i][2]*c2, ni=-s->b[i][1]*si-s->b[i][2]*si2;
            double dr=1+s->a[i][0]*c+s->a[i][1]*c2, di=-s->a[i][0]*si-s->a[i][1]*si2;
            magnitude *= (nr*nr+ni*ni)/fmax(1e-20,dr*dr+di*di);
        }
        boost=fmax(boost,10*log10(fmax(1e-20,magnitude)));
    }
    s->gain=(float)pow(10,(clampDB(gainDB)-boost)/20);
    s->enabled=enabled && hasBands;
    s->bypass=!s->enabled && fabsf(clampDB(gainDB))<0.0001f;
    memset(s->z,0,sizeof(s->z));
}
bool CMEQIsBypassed(const CMEQState *s) { return !s || s->bypass; }
float CMEQSample(CMEQState *s, unsigned channel, float sample) {
    if (!s || channel>=s->channels) return sample;
    double x=isfinite(sample) ? sample : 0;
    if (s->bypass) return (float)x;
    if (s->enabled) for (unsigned i=0;i<10;i++) if (s->activeMask & (1u<<i)) {
        double y=s->b[i][0]*x+s->z[channel][i][0];
        s->z[channel][i][0]=s->b[i][1]*x-s->a[i][0]*y+s->z[channel][i][1];
        s->z[channel][i][1]=s->b[i][2]*x-s->a[i][1]*y;
        x=y;
    }
    x *= s->gain;
    // Smooth limiting only near full scale; flat/zero-gain audio stays unchanged.
    if (x>0.98) x=0.98+0.02*tanh((x-0.98)/0.02);
    else if (x< -0.98) x= -0.98+0.02*tanh((x+0.98)/0.02);
    return (float)x;
}
void CMEQProcessInterleaved(CMEQState *s,float *samples,size_t frames,unsigned channels) {
    if (!samples || !s || channels!=s->channels) return;
    for (size_t f=0;f<frames;f++) for (unsigned c=0;c<channels;c++) samples[f*channels+c]=CMEQSample(s,c,samples[f*channels+c]);
}
