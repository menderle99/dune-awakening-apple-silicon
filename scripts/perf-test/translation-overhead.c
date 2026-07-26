// Identische Quelle, einmal nativ arm64, einmal x86-64 unter Rosetta.
// Jedes Ergebnis wird verbraucht, damit nichts wegoptimiert wird.
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <time.h>
#include <string.h>

static double now(void){struct timespec t;clock_gettime(CLOCK_MONOTONIC,&t);return t.tv_sec+t.tv_nsec/1e9;}
static uint64_t rnd(uint64_t*s){*s^=*s<<13;*s^=*s>>7;*s^=*s<<17;return *s;}

int main(void){
    double t; volatile uint64_t sink=0;

    // 1) Integer-Mix — Hashing/IDs, wie in Spiel-Logik allgegenwärtig
    t=now(); uint64_t h=1469598103934665603ULL;
    for(long i=0;i<300000000L;i++){h^=(uint64_t)i;h*=1099511628211ULL;h+=h>>29;}
    sink+=h; printf("  integer_hash    %6.2f s\n",now()-t);

    // 2) Zeigerjagd über eine ECHTE Zufallspermutation (64 MB) — Speicherlatenz,
    //    typisch für Entity-/Actor-Graphen. Jeder Schritt hängt vom vorigen ab.
    size_t n=16u<<20; uint32_t*a=malloc(n*4);
    for(size_t i=0;i<n;i++)a[i]=(uint32_t)i;
    uint64_t s=88172645463325252ULL;
    for(size_t i=n-1;i>0;i--){size_t j=rnd(&s)%(i+1);uint32_t tmp=a[i];a[i]=a[j];a[j]=tmp;}
    t=now(); uint32_t p=0;
    for(long i=0;i<30000000L;i++)p=a[p];
    sink+=p; printf("  pointer_chase   %6.2f s\n",now()-t);

    // 3) Gleitkomma — Physik, Transformationen
    t=now(); double acc=0,x=1.0000001;
    for(long i=0;i<200000000L;i++){acc+=x*x+1.0/x;x+=1e-9;}
    sink+=(uint64_t)acc; printf("  float_math      %6.2f s\n",now()-t);

    // 4) memcpy — Streaming, wie Netzwerk-/Replikationspuffer.
    //    Aus jeder Kopie ein Byte lesen, sonst bleibt nur die letzte übrig.
    size_t bs=4u<<20; char*b1=malloc(bs),*b2=malloc(bs); memset(b1,7,bs);
    t=now(); uint64_t chk=0;
    for(long i=0;i<2000L;i++){b1[i%bs]=(char)i;memcpy(b2,b1,bs);chk+=(unsigned char)b2[i%bs];}
    sink+=chk; printf("  memcpy_4MB      %6.2f s   (%.1f GB/s)\n",now()-t,2000.0*bs/(now()-t)/1e9);

    if(sink==42)printf("");
    return 0;
}
