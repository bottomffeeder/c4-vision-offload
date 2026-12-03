

#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/utsname.h>
#include <time.h>
#include <unistd.h>
#include "piolib.h"

#ifndef LIBPIO_COMMIT
#define LIBPIO_COMMIT "unknown"
#endif
enum { DATA_BASE=18, REQ_PIN=16, ACK_PIN=17, PROGRAM_LENGTH=24 };
enum { RX_NATIVE_WORDS=8, RX_JOINED_WORDS=2*RX_NATIVE_WORDS, BURST_WORDS=8,
       CREDIT_RX_LEVEL_LT=RX_JOINED_WORDS-BURST_WORDS+1 };
enum { CREDIT_OUT_NORMAL=0, CREDIT_OUT_LOW=2 };
enum { MAX_PACKET=614528, FULL_PAYLOAD=614400 };
enum { DMA_BUFFER_BYTES=32768, DMA_BUFFER_COUNT=2 };
enum { VERIFY=0, CROP_SKIP=1, CROP=2, FULL=3 };
static const char *MODE_NAME[]={"VERIFY","CROP_SKIP","CROP","FULL"};
static const char REVISION[]="mantis-r2-receiver-c3-v7";

static volatile sig_atomic_t interrupted;
static void on_signal(int sig) { if(!interrupted) interrupted=sig; }
static double now(void) {
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC,&ts);
    return ts.tv_sec+ts.tv_nsec/1e9;
}

struct rx_dma_metrics {
    unsigned queue_calls,read_calls,max_pending;
    double queue_seconds,read_seconds;
};
static int rx_packet_body(PIO pio,unsigned sm,unsigned bytes,uint8_t *data,struct rx_dma_metrics *m) {
    memset(m,0,sizeof(*m));
    if(!bytes || bytes>MAX_PACKET-32 || bytes%32) { errno=EINVAL; return -1; }
    if(interrupted || pio_get_error(pio)) { errno=EINTR; return -1; }

    if(bytes<=DMA_BUFFER_BYTES) {
        double started=now();
        int rc=pio_sm_xfer_data(pio,sm,PIO_DIR_FROM_SM,bytes,data);
        m->read_calls=1; m->max_pending=1; m->read_seconds=now()-started;
        return rc<0 || interrupted || pio_get_error(pio) ? -1:0;
    }
    unsigned length[DMA_BUFFER_COUNT]={0},issued=0,taken=0,remaining=bytes,copied=0;
    while(remaining || taken<issued) {
        while(remaining && issued-taken<DMA_BUFFER_COUNT) {
            if(interrupted || pio_get_error(pio)) { errno=EINTR; return -1; }
            unsigned amount=remaining>DMA_BUFFER_BYTES ? DMA_BUFFER_BYTES:remaining;
            double started=now();

            int rc=pio_sm_xfer_data(pio,sm,PIO_DIR_FROM_SM,amount,NULL);
            m->queue_calls++; m->queue_seconds+=now()-started;
            if(rc<0 || interrupted || pio_get_error(pio)) {
                fprintf(stderr,"RX prequeue failed; v7 needs kernel non-cyclic RX queue support. Roll back to v6.\n");
                return -1;
            }
            length[issued%DMA_BUFFER_COUNT]=amount; issued++; remaining-=amount;
            if(issued-taken>m->max_pending) m->max_pending=issued-taken;
        }
        if(interrupted || pio_get_error(pio)) { errno=EINTR; return -1; }
        unsigned amount=length[taken%DMA_BUFFER_COUNT];
        double started=now();
        int rc=pio_sm_xfer_data(pio,sm,PIO_DIR_FROM_SM,amount,data+copied);
        m->read_calls++; m->read_seconds+=now()-started;
        if(rc<0 || interrupted || pio_get_error(pio)) return -1;

        copied+=amount; taken++;
    }
    return copied==bytes ? 0:-1;
}

static uint32_t crc_table[8][256];
static void crc_init(void) {
    for(unsigned i=0;i<256;i++) {
        uint32_t c=i;
        for(unsigned j=0;j<8;j++) c=(c>>1)^((c&1)?0xedb88320u:0);
        crc_table[0][i]=c;
    }
    for(unsigned t=1;t<8;t++)
        for(unsigned i=0;i<256;i++) crc_table[t][i]=(crc_table[t-1][i]>>8)^crc_table[0][crc_table[t-1][i]&255];
}
static uint32_t crc32(const uint8_t *p,size_t n) {
    uint32_t c=~0u;
    while(n>=8) {
        c^=(uint32_t)p[0]|(uint32_t)p[1]<<8|(uint32_t)p[2]<<16|(uint32_t)p[3]<<24;
        c=crc_table[7][c&255]^crc_table[6][(c>>8)&255]^crc_table[5][(c>>16)&255]^crc_table[4][c>>24]^
          crc_table[3][p[4]]^crc_table[2][p[5]]^crc_table[1][p[6]]^crc_table[0][p[7]];
        p+=8; n-=8;
    }
    while(n--) c=crc_table[0][(c^*p++)&255]^(c>>8);
    return ~c;
}

static uint32_t be32(const uint8_t *p) { return (uint32_t)p[0]<<24|(uint32_t)p[1]<<16|(uint32_t)p[2]<<8|p[3]; }
static unsigned be16(const uint8_t *p) { return (unsigned)p[0]<<8|p[1]; }
static const char *kind_name(const uint8_t *p) {
    if(!memcmp(p,"PFR4",4)) return "FULL";
    return p[6]==1 ? "FULL" : p[6]==2 ? "CROP" : p[6]==3 ? "EMPTY" : "INVALID";
}

static bool link_fill(const uint8_t *p) {
    for(unsigned i=4;i<32;i++) if(p[i]!=p[i%4]) return false;
    return true;
}
static unsigned header_bytes(const uint8_t *p) {
    if(p[5]!=1 || p[7]!=32 || !be32(p+16) || !be32(p+20) || be32(p+28)!=crc32(p,28)) return 0;
    unsigned w=be16(p+8),h=be16(p+10),payload=be32(p+12),total=be32(p+24);
    if(!memcmp(p,"PFR4",4))
        return p[4]==4 && p[6]==15 && w==640 && h==480 && payload==FULL_PAYLOAD && total==MAX_PACKET ? total:0;
    if(memcmp(p,"PFR5",4) || p[4]!=5 || p[6]<1 || p[6]>3 || w>640 || h>480 || payload!=w*h*2) return 0;
    if((p[6]==1 && (w!=640 || h!=480)) || (p[6]==2 && (!w || !h)) || (p[6]==3 && (w || h || payload))) return 0;
    return total==128+payload+(32-payload%32)%32 && total<=MAX_PACKET ? total:0;
}

static bool roi2_valid(const uint8_t *r,uint32_t id) {
    unsigned flags=r[5],members=be16(r+16),count=be32(r+20),diag=be16(r+58);
    unsigned lane=(diag>>10)&7,lanes=(diag>>7)&7;
    bool hit=diag&0x8000,fallback=diag&0x4000,prev=diag&0x2000,bypass=flags&64;
    uint32_t tail=be32(r+46),median=be32(r+50);
    int shift=(int16_t)be16(r+24);
    if(memcmp(r,"ROI2",4) || r[4]!=2 || r[6]!=32 || r[7]!=16 || be32(r+8)!=id || r[18]!=8 || r[19]!=8 ||
       be32(r+54)!=5 || count>307200 || be16(r+26)>480 || be16(r+28)>640 || shift<-255 || shift>255 ||
       be32(r+60)!=crc32(r,60)) return false;
    if((flags&128) && !(flags&8)) return false;
    if(id<=4) {
        if(flags!=(id==4?3u:1u) || members!=id || count || shift || be16(r+26) || be16(r+28) ||
           median || diag || !tail || (id<4 && be32(r+12))) return false;
    } else if(bypass) {
        if(flags!=0x42 || members!=4 || count || shift || be16(r+26) || be16(r+28) || tail || median ||
           hit || fallback || prev || lane || lanes!=3) return false;
    } else {
        if((flags&0x67)!=38 || members!=4 || !tail || median>tail) return false;
        if(lanes!=3 || lane>=lanes || hit==fallback || (hit && !prev) || (fallback && lane)) return false;
    }
    if(flags&8) {
        if(count<100 || be16(r+30)>be16(r+34) || be16(r+34)>=640 || be16(r+32)>be16(r+36) || be16(r+36)>=480 ||
           be16(r+38)>be16(r+42) || be16(r+42)>=640 || be16(r+40)>be16(r+44) || be16(r+44)>=480) return false;
    } else {
        if((id>4 && count>=100) || (flags&16)) return false;
        for(unsigned i=30;i<46;i++) if(r[i]) return false;
    }
    return true;
}

static bool packet_valid(const uint8_t *p,unsigned bytes,unsigned mode) {
    if(bytes<128 || header_bytes(p)!=bytes) return false;
    const uint8_t *r=p+bytes-96,*end=p+bytes-32;
    unsigned payload=be32(p+12),w=be16(p+8),h=be16(p+10);
    uint32_t id=be32(p+16);
    if(!roi2_valid(r,id) || memcmp(end,"END1",4) || be32(end+4)!=id || be32(end+8)!=w*h ||
       be32(end+12)!=crc32(p+32,payload) || !be32(end+20) || be32(end+24)!=bytes ||
       be32(end+28)!=crc32(end,28)) return false;

    bool bypass=r[5]&64;
    if(!memcmp(p,"PFR4",4))
        return mode==FULL ? (id<=4 || bypass) : mode==VERIFY && !bypass;
    if(mode==FULL || bypass) return false;
    for(unsigned i=32+payload;i<bytes-96;i++) if(p[i]) return false;
    unsigned kind=id<=4 ? (mode==CROP_SKIP ? 3u:1u) : !(r[5]&8) ? (mode==CROP_SKIP ? 3u:1u) : 2u;
    if(p[6]!=kind) return false;
    unsigned off=(r[5]&16) ? 30:38;
    return kind!=2 || (w==be16(r+off+4)-be16(r+off)+1u && h==be16(r+off+6)-be16(r+off+2)+1u);
}

static void print_fault(const uint8_t *p,unsigned bytes) {
    for(unsigned i=0;i+128<=bytes;i++) {
        const uint8_t *d=p+i;
        if(memcmp(d,"PFD1",4) || d[4]!=3 || d[5] || be16(d+6)!=128 || be32(d+124)!=crc32(d,124)) continue;
        static const char *FLAG[]={"capture_timeout","adapter_error","writer_frame_error","fifo_overflow",
            "stream_failed","writer_abort","engine_failed","link_read_error","writer_busy","frame_valid",
            "pending_write","ending_frame","aborting_frame","memory_failed","camera_config_error","capture_pending"};
        uint32_t flags=be32(d+8),state=be32(d+40);
        fprintf(stderr,"FPGA fault record at byte %u: flags 0x%04" PRIx32,i,flags);
        for(unsigned b=0;b<16;b++) if(flags&(1u<<b)) fprintf(stderr," %s",FLAG[b]);
        fprintf(stderr,"\n  received %" PRIu32 " committed %" PRIu32 " expected %" PRIu32 " pixels; timer %" PRIu32
            "; starts %" PRIu32 " ends %" PRIu32 " requests %" PRIu32 "; slot state 0x%08" PRIx32
            "; offered frame %" PRIu32 "; capture %" PRIu32 " period %" PRIu32 " cycles\n",
            be32(d+12),be32(d+16),be32(d+20),be32(d+24),be32(d+28),be32(d+32),be32(d+36),state,
            be32(d+44),be32(d+52),be32(d+56));
        return;
    }
    fprintf(stderr,"No CRC-valid PFD1 fault record in the rejected packet.\n");
}

enum buffer_state { FREE, FILLING, READY, PROCESSING };
struct slot {
    uint8_t *data; enum buffer_state state; unsigned trial,bytes;
    double receive_s,acquired_at,wait_s,header_s,body_s;
    struct rx_dma_metrics dma;
};
struct pipeline {
    pthread_mutex_t mutex; pthread_cond_t changed; pthread_t main_thread;
    struct slot slots[2];
    atomic_bool stop,failure; bool producer_done;
    unsigned trials,timeout_s,mode,completed,acquired,forwarded;
    FILE *report; const char *failed_path; double run_start;
};
static int wait_tick(struct pipeline *p) {
    struct timespec t; clock_gettime(CLOCK_MONOTONIC,&t);
    t.tv_nsec+=100000000; if(t.tv_nsec>=1000000000) { t.tv_sec++; t.tv_nsec-=1000000000; }
    return pthread_cond_timedwait(&p->changed,&p->mutex,&t);
}
static void fault(struct pipeline *p) {

    atomic_store(&p->failure,true); pthread_kill(p->main_thread,SIGUSR1);
    pthread_mutex_lock(&p->mutex); pthread_cond_broadcast(&p->changed); pthread_mutex_unlock(&p->mutex);
}
static bool forward(struct pipeline *p,const uint8_t *data,unsigned bytes) {
    size_t sent=0; const double deadline=now()+p->timeout_s;
    while(sent<bytes) {
        if(atomic_load(&p->stop)) { errno=EINTR; return false; }
        if(now()>=deadline) { errno=ETIMEDOUT; return false; }
        struct pollfd fd={.fd=STDOUT_FILENO,.events=POLLOUT};
        int ready=poll(&fd,1,100);
        if(ready<0) { if(errno==EINTR) continue; return false; }
        if(!ready) continue;
        if(fd.revents&(POLLERR|POLLHUP|POLLNVAL)) { errno=EPIPE; return false; }
        size_t amount=bytes-sent>65536 ? 65536 : bytes-sent;
        ssize_t written=write(STDOUT_FILENO,data+sent,amount);
        if(written<0) { if(errno==EAGAIN || errno==EINTR) continue; return false; }
        sent+=(size_t)written;
    }
    return true;
}
static void *consume(void *arg) {
    struct pipeline *p=arg;
    uint32_t previous_id=0,previous_capture=0,previous_period=0;
    uint8_t previous_roi[64]={0};
    for(unsigned t=0;t<p->trials;t++) {
        struct slot *s=&p->slots[t%2];
        pthread_mutex_lock(&p->mutex);
        while(s->state!=READY && !p->producer_done && !atomic_load(&p->stop)) wait_tick(p);
        bool available=s->state==READY && !atomic_load(&p->stop);
        if(available) s->state=PROCESSING;
        pthread_mutex_unlock(&p->mutex);
        if(!available) break;
        const uint8_t *b=s->data;
        double started=now();
        bool valid=s->trial==t+1 && packet_valid(b,s->bytes,p->mode);
        uint32_t id=valid ? be32(b+16) : 0;
        bool second=p->mode==VERIFY && (t%2)==1;
        bool fresh=valid && !memcmp(b,second || p->mode==FULL ? "PFR4":"PFR5",4) &&
            (second ? id==previous_id && !memcmp(b+s->bytes-96,previous_roi,64) &&
                      be32(b+20)==previous_capture && be32(b+s->bytes-12)==previous_period
                    : id==previous_id+1);
        double validated=now();
        bool sent=false;
        if(fresh) sent=forward(p,b,s->bytes);
        else {
            FILE *f=fopen(p->failed_path,"wbx");
            if(f) { fwrite(b,1,s->bytes,f); fclose(f); }
            fprintf(stderr,"Rejected packet %u (%s); saved to %s\n",t+1,valid ? "out of order":"invalid",p->failed_path);
            print_fault(b,s->bytes);
        }
        double done=now();
        if(!sent) { if(fresh) perror("Forward packet"); fault(p); }
        else p->forwarded++;
        fprintf(p->report,"%s    {\"trial\": %u, \"frame_id\": %" PRIu32 ", \"kind\": \"%s\", \"packet_bytes\": %u,"
            " \"payload_bytes\": %" PRIu32 ", \"payload_crc32\": \"%08" PRIx32 "\", \"valid\": %s, \"forwarded\": %s,"
            " \"receive_seconds\": %.9f, \"acquired_at_seconds\": %.9f, \"validation_seconds\": %.9f,"
            " \"pipe_seconds\": %.9f, \"completed_at_seconds\": %.9f, \"host_buffer_wait_seconds\": %.9f,"
            " \"header_transfer_seconds\": %.9f, \"body_transfer_seconds\": %.9f,"
            " \"dma_queue_calls\": %u, \"dma_read_calls\": %u, \"dma_max_pending\": %u,"
            " \"dma_queue_seconds\": %.9f, \"dma_wait_copy_seconds\": %.9f}",
            p->completed ? ",\n":"",t+1,id,valid ? kind_name(b):"INVALID",s->bytes,valid ? be32(b+12):0,
            valid ? be32(b+s->bytes-20):0,fresh ? "true":"false",sent ? "true":"false",s->receive_s,s->acquired_at,
            validated-started,done-validated,done-p->run_start,s->wait_s,s->header_s,s->body_s,
            s->dma.queue_calls,s->dma.read_calls,s->dma.max_pending,s->dma.queue_seconds,s->dma.read_seconds);
        fflush(p->report);
        p->completed++;
        if(t==0 || (t+1)%150==0 || !sent)
            fprintf(stderr,"packet %u  frame %" PRIu32 "  %s  %u bytes  %s\n",t+1,id,valid ? kind_name(b):"INVALID",
                    s->bytes,sent ? "OK":"STOP");
        previous_id=id;
        if(valid && !second) { memcpy(previous_roi,b+s->bytes-96,64); previous_capture=be32(b+20); previous_period=be32(b+s->bytes-12); }
        pthread_mutex_lock(&p->mutex); s->state=FREE; pthread_cond_broadcast(&p->changed); pthread_mutex_unlock(&p->mutex);
        if(!sent) { atomic_store(&p->stop,true); break; }
    }
    return NULL;
}

static unsigned number(const char *s,unsigned max) {
    char *end; errno=0; unsigned long v=strtoul(s,&end,10);
    if(errno || !*s || *end || v>max) { fprintf(stderr,"Invalid number: %s\n",s); exit(2); }
    return (unsigned)v;
}

int main(int argc,char **argv) {
    unsigned trials=0,timeout_s=120,mode=4;
    const char *output=NULL,*failed=NULL;
    for(int i=1;i+1<argc;i+=2) {
        if(!strcmp(argv[i],"--trials")) trials=number(argv[i+1],60000);
        else if(!strcmp(argv[i],"--timeout")) timeout_s=number(argv[i+1],120);
        else if(!strcmp(argv[i],"--output")) output=argv[i+1];
        else if(!strcmp(argv[i],"--failed")) failed=argv[i+1];
        else if(!strcmp(argv[i],"--mode")) for(unsigned m=0;m<4;m++) if(!strcmp(argv[i+1],MODE_NAME[m])) mode=m;
    }
    if(argc%2==0 || !trials || !timeout_s || mode>3 || mode==CROP || !output || !failed || (mode==VERIFY && trials%2)) {
        fprintf(stderr,"Usage: %s --mode VERIFY|CROP_SKIP|FULL --trials 1..60000 [--timeout 1..120]"
                " --output report.json --failed failed.packet\n"
                "The caller sets and holds GPIO2/3 MODE before launch; VERIFY needs an even packet count.\n"
                "MODE CROP faults C3 and is refused.\n",argv[0]);
        return 2;
    }
    FILE *report=fopen(output,"wx");
    if(!report) { perror(output); return 2; }
    setvbuf(stderr,NULL,_IOLBF,0);
    signal(SIGPIPE,SIG_IGN);
    struct sigaction sa={0}; sa.sa_handler=on_signal; sigemptyset(&sa.sa_mask);
    sigaction(SIGINT,&sa,NULL); sigaction(SIGTERM,&sa,NULL); sigaction(SIGALRM,&sa,NULL); sigaction(SIGUSR1,&sa,NULL);
    uint8_t *buffer=malloc((size_t)MAX_PACKET*2);
    if(!buffer) { perror("Packet buffers"); fclose(report); return 2; }
    crc_init();
    PIO pio=pio_open(0);
    if(!pio || PIO_IS_ERR(pio)) { fprintf(stderr,"Cannot open /dev/pio0 (gpio group?).\n"); free(buffer); fclose(report); return 2; }
    pio_select(pio);
    pio_enable_fatal_errors(pio,false);
    int sm=pio_claim_unused_sm(pio,false),rc=1;
    if(sm<0) { fprintf(stderr,"No unused PIO state machine.\n"); pio_close(pio); free(buffer); fclose(report); return 2; }

    uint16_t instructions[PROGRAM_LENGTH];
    pio_program_t program={.instructions=instructions,.length=PROGRAM_LENGTH,.origin=-1};
    instructions[0]=pio_encode_set(pio_pins,0);
    instructions[1]=pio_encode_wait_gpio(true,ACK_PIN);
    instructions[2]=pio_encode_mov(pio_y,pio_status);
    instructions[3]=pio_encode_jmp_not_y(2);
    instructions[4]=pio_encode_set(pio_pins,1);
    instructions[5]=pio_encode_wait_gpio(false,ACK_PIN);
    instructions[6]=pio_encode_nop()|pio_encode_delay(1);
    instructions[7]=pio_encode_jmp_pin(5);
    instructions[8]=pio_encode_set(pio_y,31);
    instructions[9]=pio_encode_wait_gpio(true,ACK_PIN);
    instructions[10]=pio_encode_nop();
    instructions[11]=pio_encode_jmp_pin(13);
    instructions[12]=pio_encode_jmp(9);
    instructions[13]=pio_encode_in(pio_pins,8);
    instructions[14]=pio_encode_wait_gpio(false,ACK_PIN);
    instructions[15]=pio_encode_jmp_pin(14);
    instructions[16]=pio_encode_jmp_y_dec(9);
    instructions[17]=pio_encode_set(pio_pins,0);
    instructions[18]=pio_encode_wait_gpio(true,ACK_PIN);
    instructions[19]=pio_encode_nop()|pio_encode_delay(1);
    instructions[20]=pio_encode_jmp_pin(22);
    instructions[21]=pio_encode_jmp(18);
    instructions[22]=pio_encode_jmp_x_dec(2);
    instructions[23]=pio_encode_jmp(23);
    uint offset=pio_add_program(pio,&program);
    if(offset==PIO_ORIGIN_INVALID) goto release_sm;

    gpio_set_outover(REQ_PIN,CREDIT_OUT_LOW);
    pio_sm_set_enabled(pio,sm,false);
    uint32_t inputs=(255u<<DATA_BASE)|(1u<<ACK_PIN),reqmask=1u<<REQ_PIN;
    pio_sm_set_pindirs_with_mask(pio,sm,0,inputs|reqmask);
    pio_sm_set_pins_with_mask(pio,sm,0,reqmask);
    for(unsigned pin=DATA_BASE;pin<DATA_BASE+8;pin++) { pio_gpio_init(pio,pin); gpio_set_input_enabled(pin,true); gpio_set_pulls(pin,false,false); }
    pio_gpio_init(pio,ACK_PIN); gpio_set_input_enabled(ACK_PIN,true); gpio_set_pulls(ACK_PIN,false,true);
    pio_gpio_init(pio,REQ_PIN); gpio_set_pulls(REQ_PIN,false,true);
    gpio_set_outover(REQ_PIN,CREDIT_OUT_LOW);
    pio_sm_set_pindirs_with_mask(pio,sm,reqmask,inputs|reqmask);
    if(pio_get_error(pio)) { fprintf(stderr,"PIO GPIO setup failed.\n"); goto cleanup; }
    fprintf(stderr,"PIO ready (%s): D0..D7 GPIO18..25, CREDIT GPIO16, STROBE GPIO17, MODE %s.\n"
            "Press/release SW1 ONCE now, wait for solid LED, then press Enter.\n",REVISION,MODE_NAME[mode]);
    char line[64];
    if(!fgets(line,sizeof(line),stdin) || interrupted) goto cleanup;
    nanosleep(&(struct timespec){.tv_sec=0,.tv_nsec=10000000},NULL);
    const uint32_t pio_clock=clock_get_hz(clk_sys);
    if(pio_clock!=200000000) { fprintf(stderr,"PIO clock must be 200 MHz; got %" PRIu32 " Hz.\n",pio_clock); goto cleanup; }
    if(pio_get_fifo_depth(pio)!=RX_NATIVE_WORDS) {
        fprintf(stderr,"Expected RP1's 8-word native FIFO before RX joining.\n"); goto cleanup;
    }
    pio_sm_config config=pio_get_default_sm_config();
    sm_config_set_set_pins(&config,REQ_PIN,1);
    sm_config_set_in_pins(&config,DATA_BASE);
    sm_config_set_jmp_pin(&config,ACK_PIN);

    sm_config_set_mov_status(&config,STATUS_RX_LESSTHAN,CREDIT_RX_LEVEL_LT);
    sm_config_set_in_shift(&config,true,true,32);
    sm_config_set_clkdiv(&config,1.0f);
    sm_config_set_wrap(&config,offset,offset+PROGRAM_LENGTH-1);
    struct utsname uts; uname(&uts);
    fprintf(report,"{\n  \"receiver_revision\": \"%s\",\n  \"mode\": \"%s\",\n  \"kernel\": \"%s\",\n"
        "  \"piolib_commit\": \"%s\",\n  \"reported_pio_clock_hz\": %" PRIu32 ",\n  \"burst_bytes\": 32,\n"
        "  \"DMA_buffer_bytes\": 32768,\n  \"DMA_buffer_count\": 2,\n  \"host_packet_buffers\": 2,\n",
        REVISION,MODE_NAME[mode],uts.release,LIBPIO_COMMIT,pio_clock);
    fprintf(report,"  \"rx_fifo_native_words\": %u,\n  \"rx_fifo_joined_words\": %u,\n"
        "  \"credit_rx_level_less_than\": %u,\n  \"body_dma_policy\": \"packet-bounded-prequeue2-over32768\",\n"
        "  \"cpu_scheduling_changed\": false,\n  \"trials\": [\n",RX_NATIVE_WORDS,RX_JOINED_WORDS,CREDIT_RX_LEVEL_LT);
    struct pipeline pipe={0};
    unsigned fill_bursts=0;
    atomic_init(&pipe.stop,false); atomic_init(&pipe.failure,false);
    pipe.main_thread=pthread_self(); pipe.trials=trials; pipe.timeout_s=timeout_s; pipe.mode=mode;
    pipe.report=report; pipe.failed_path=failed; pipe.run_start=now();
    pipe.slots[0].data=buffer; pipe.slots[1].data=buffer+MAX_PACKET;
    pthread_condattr_t attr; pthread_condattr_init(&attr); pthread_condattr_setclock(&attr,CLOCK_MONOTONIC);
    if(pthread_mutex_init(&pipe.mutex,NULL) || pthread_cond_init(&pipe.changed,&attr)) { fprintf(stderr,"Thread setup failed.\n"); goto cleanup; }
    pthread_condattr_destroy(&attr);
    int stdout_flags=fcntl(STDOUT_FILENO,F_GETFL);
    if(stdout_flags<0 || fcntl(STDOUT_FILENO,F_SETFL,stdout_flags|O_NONBLOCK)<0) { perror("Non-blocking stdout"); goto cleanup; }

    const uint64_t bursts=(uint64_t)(MAX_PACKET/32)*trials;
    pio_sm_set_enabled(pio,sm,false);
    pio_sm_set_pins_with_mask(pio,sm,0,reqmask);
    sm_config_set_fifo_join(&config,PIO_FIFO_JOIN_NONE);
    pio_sm_init(pio,sm,offset,&config);
    pio_sm_put_blocking(pio,sm,(uint32_t)(bursts-1));
    pio_sm_exec(pio,sm,pio_encode_pull(false,true));
    pio_sm_exec(pio,sm,pio_encode_mov(pio_x,pio_osr));
    sm_config_set_fifo_join(&config,PIO_FIFO_JOIN_RX);
    pio_sm_set_config(pio,sm,&config);

    pio_sm_restart(pio,sm);
    pio_sm_clear_fifos(pio,sm);
    unsigned stale_words=0;
    while(!pio_sm_is_rx_fifo_empty(pio,sm) && stale_words<16) { (void)pio_sm_get(pio,sm); stale_words++; }
    if(!pio_sm_is_rx_fifo_empty(pio,sm) || pio_get_error(pio)) { fprintf(stderr,"PIO RX FIFO did not empty.\n"); goto finish; }
    if(stale_words) fprintf(stderr,"Drained %u stale RX words after the FIFO clear.\n",stale_words);
    pio_sm_exec(pio,sm,pio_encode_set(pio_pins,0));
    if(pio_sm_config_xfer(pio,sm,PIO_DIR_FROM_SM,DMA_BUFFER_BYTES,DMA_BUFFER_COUNT)<0 || pio_get_error(pio)) { perror("RX DMA"); goto finish; }

    sigset_t blocked,old; sigemptyset(&blocked);
    sigaddset(&blocked,SIGINT); sigaddset(&blocked,SIGTERM); sigaddset(&blocked,SIGALRM); sigaddset(&blocked,SIGUSR1);
    pthread_sigmask(SIG_BLOCK,&blocked,&old);
    pthread_t consumer;
    bool started=!pthread_create(&consumer,NULL,consume,&pipe);
    pthread_sigmask(SIG_SETMASK,&old,NULL);
    if(!started) { fprintf(stderr,"Consumer thread failed.\n"); goto finish; }
    for(unsigned t=0;t<trials && !interrupted;t++) {
        struct slot *s=&pipe.slots[t%2];
        double wait_start=now();
        pthread_mutex_lock(&pipe.mutex);
        while(s->state!=FREE && !interrupted && !atomic_load(&pipe.stop) && now()-wait_start<=timeout_s) wait_tick(&pipe);
        bool ok=s->state==FREE && !interrupted && !atomic_load(&pipe.stop) && !atomic_load(&pipe.failure);
        if(ok) s->state=FILLING;
        pthread_mutex_unlock(&pipe.mutex);
        if(!ok) break;
        double start=now();
        alarm(timeout_s);
        if(t==0) { gpio_set_outover(REQ_PIN,CREDIT_OUT_NORMAL); pio_sm_set_enabled(pio,sm,true); }

        double header_start=now();
        int received=interrupted ? -1 : pio_sm_xfer_data(pio,sm,PIO_DIR_FROM_SM,32,s->data);

        while(t==0 && received>=0 && !interrupted && fill_bursts<8 && link_fill(s->data)) {
            fill_bursts++;
            received=pio_sm_xfer_data(pio,sm,PIO_DIR_FROM_SM,32,s->data);
        }
        if(t==0 && fill_bursts) fprintf(stderr,"Discarded %u leading link-fill burst(s) (one word x8) before packet 1.\n",fill_bursts);
        unsigned bytes=received<0 ? 0 : header_bytes(s->data);
        if(received>=0 && !bytes) bytes=256;
        double body_start=now();
        struct rx_dma_metrics dma={0};
        if(received>=0 && !interrupted) received=rx_packet_body(pio,sm,bytes-32,s->data+32,&dma);
        double acquired=now();
        alarm(0);
        if(received<0 || interrupted || pio_get_error(pio)) {
            fprintf(stderr,"Receive failed/timeout (signal %d, errno %d). Reset the FPGA before retrying.\n",(int)interrupted,errno);
            pthread_mutex_lock(&pipe.mutex); s->state=FREE; pthread_mutex_unlock(&pipe.mutex);
            break;
        }
        pthread_mutex_lock(&pipe.mutex);
        s->trial=t+1; s->bytes=bytes; s->receive_s=acquired-start; s->acquired_at=acquired-pipe.run_start;
        s->header_s=body_start-header_start; s->body_s=acquired-body_start; s->dma=dma;
        s->wait_s=start-wait_start; s->state=READY; pipe.acquired++;
        pthread_cond_broadcast(&pipe.changed);
        pthread_mutex_unlock(&pipe.mutex);
    }
    alarm(0);
    gpio_set_outover(REQ_PIN,CREDIT_OUT_LOW);
    pio_sm_set_enabled(pio,sm,false);
    if(interrupted && interrupted!=SIGUSR1) atomic_store(&pipe.stop,true);
    pthread_mutex_lock(&pipe.mutex); pipe.producer_done=true; pthread_cond_broadcast(&pipe.changed); pthread_mutex_unlock(&pipe.mutex);
    if(pthread_join(consumer,NULL)) { fprintf(stderr,"Consumer join failed.\n"); _Exit(1); }
    rc=pipe.completed==trials && pipe.forwarded==trials && !atomic_load(&pipe.failure) && !interrupted ? 0:1;
finish:
    fprintf(report,"\n  ],\n  \"completed\": %u,\n  \"acquired\": %u,\n  \"forwarded\": %u,\n  \"passed\": %s,\n"
        "  \"leading_link_fill_bursts\": %u,\n  \"run_seconds\": %.9f\n}\n",pipe.completed,pipe.acquired,pipe.forwarded,
        rc==0 ? "true":"false",fill_bursts,now()-pipe.run_start);
    fflush(report);
    fprintf(stderr,"Receiver report %s: %s\n",output,rc==0 ? "PASS":"STOPPED");
cleanup:

    gpio_set_outover(REQ_PIN,CREDIT_OUT_LOW);
    pio_sm_set_enabled(pio,sm,false);
    pio_sm_clear_fifos(pio,sm);
    pio_sm_restart(pio,sm);
    pio_sm_set_pins_with_mask(pio,sm,0,reqmask);
    pio_sm_set_pindirs_with_mask(pio,sm,0,inputs|reqmask);
    gpio_set_outover(REQ_PIN,CREDIT_OUT_NORMAL);
    pio_remove_program(pio,&program,offset);
release_sm:
    pio_sm_unclaim(pio,sm); pio_close(pio);
    free(buffer); fclose(report);
    return rc;
}
