#include "Vdc_gb_fb.h"
#include "verilated.h"
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <deque>
#include <iostream>
#include <stdexcept>
#include <string>
#include <vector>

#ifndef TEST_LATENCY
#define TEST_LATENCY 5
#endif
#ifndef TEST_FILTER
#define TEST_FILTER 1
#endif
static void require(bool ok, const std::string& message) {
    if (!ok) throw std::runtime_error(message);
}
static uint32_t pattern(int id, int x, int y) {
    // Distinct corners, discontinuities, both axes, and a distinct field ID.
    unsigned r = (x*7 + y*3 + id*73 + ((x/13 ^ y/11)&1)*91)&255;
    unsigned g = (x*3 + y*11 + id*37)&255;
    unsigned b = (x*13 + y*5 + id*109)&255;
    return (r<<16)|(g<<8)|b;
}
static uint16_t pack(uint32_t p) {
    return ((p>>8)&0xf800)|((p>>5)&0x7e0)|((p>>3)&0x1f);
}
static std::array<int,3> pixel(int id,int x,int y) {
    auto p=pack(pattern(id,x,y));
    int r=(p>>11)&31, g=(p>>5)&63, b=p&31;
    return {r*8+r/4,g*4+g/16,b*8+b/4};
}
struct Expected { uint32_t rgb; int x,y,id; bool exact; };
static int slope(int extent,int src) {
    return std::max(2,extent%src == 0 ? extent/src+1 : int(std::round(double(extent)/src)));
}
static int g_rows=240;   // the source picture's lines
static Expected reference(bool lcd,int x,int y,int id,bool enabled) {
    const int w=lcd?480:720,h=lcd?320:480;
    const int iw=lcd?427:720,left=(w-iw)/2;
    if (!enabled || x<left || x>=left+iw || y<0 || y>=h || x>=w)
        return {0,x,y,id,true};
    double sx=std::clamp((x-left+0.5)*320/iw-0.5,0.0,319.0);
    double sy=std::clamp((y+0.5)*240/h-0.5,0.0,239.0);
    int x0=int(sx),y0=int(sy),x1=std::min(319,x0+1),y1=std::min(g_rows-1,y0+1);
    if (y0>=g_rows) return {0,x,y,id,true};   // below the picture: black, whatever the memory holds
    double fx=sx-x0,fy=sy-y0;
    if (y1==y0) fy=0;
    if (TEST_FILTER) {
        fx=std::clamp((fx-0.5)*slope(iw,320)+0.5,0.0,1.0);
        fy=std::clamp((fy-0.5)*slope(h,240)+0.5,0.0,1.0);
    } else { fx=fx>=0.5; fy=fy>=0.5; }
    auto a=pixel(id,x0,y0),b=pixel(id,x1,y0),c=pixel(id,x0,y1),d=pixel(id,x1,y1);
    uint32_t out=0;
    for(int k=0;k<3;k++) {
        int v=int(std::round(a[k]*(1-fx)*(1-fy)+b[k]*fx*(1-fy)+c[k]*(1-fx)*fy+d[k]*fx*fy));
        out=(out<<8)|v;
    }
    return {out,x,y,id,!TEST_FILTER || ((fx==0 || fx==1)&&(fy==0 || fy==1))};
}

// Pin-level asynchronous SRAM. Data is only valid after tAA/tOE. Writes
// commit on WE rising. Check pulse width, setup/hold, turnaround, masks,
// contention, and that every captured source word has the intended phase.
struct Sram {
    std::vector<uint16_t> mem=std::vector<uint16_t>(1<<18,0xdead);
    std::array<int,3> id{-1,-1,-1}, count{0,0,0};
    std::array<bool,3> complete{false,false,false};
    bool old_we=true,old_dir=false,old_oe=true;
    uint32_t old_addr=0,old_data=0,latched_addr=0,latched_data=0;
    uint64_t address_time=0,oe_time=0,we_time=0,write_end=0,release_time=0;
    unsigned reads=0,writes=0,finished=0;
    int newest_bank=-1, protect=-1;
    // The three-bank handover: a completed field is published unless the previous one has not been taken yet (then it is dropped
    // and its bank written again).
    int pending=-1, shown=-1, done_bank=-1;
    // at the next field's start, as the module does
    void field_end() { if(done_bank>=0 && pending<0) pending=done_bank; done_bank=-1; }
    uint16_t data(uint64_t t,const Vdc_gb_fb& d) const {
        if (!d.sram_ceN && !d.sram_oeN && !d.sram_dataDir && d.sram_weN &&
             t-address_time>=15000 && t-oe_time>=7000) return mem.at(d.sram_address);
        return 0xbad0;
    }
    void update(uint64_t t,const Vdc_gb_fb& d,int source_id) {
        require(d.sram_ceN==0 && d.sram_writeMaskN==0,"SRAM chip/byte enables");
        require(d.sram_oeN || (!d.sram_dataDir && d.sram_weN),"SRAM bus contention");
        if(d.sram_address!=old_addr) {
            require(old_we,"address changed during write");
            require(!write_end || t-write_end>=3000,"write address hold <3ns");
            address_time=t;
        }
        if(!d.sram_oeN && old_oe) {
            require(!old_dir && t-release_time>=6000,"read turnaround <6ns");
            oe_time=t; reads++;
        }
        if(!d.sram_weN && old_we) {
            require(d.sram_dataDir && d.sram_oeN,"write direction/OE");
            require(t-address_time>=6000,"write address setup <6ns");
            we_time=t;latched_addr=d.sram_address;latched_data=d.sram_dataOut;
        }
        if(!old_we) require(d.sram_address==latched_addr && d.sram_dataOut==latched_data,"unstable write bus");
        if(d.sram_weN && !old_we) {
            require(t-we_time>=12000,"WE pulse <12ns");
            require(d.sram_dataDir,"write data released before WE rising");
            int bank=latched_addr/76800,offset=latched_addr%76800;
            require(bank<3,"capture outside the three banks");
            require(bank!=pending,"producer overwrote the published bank");
            require(bank!=protect,"producer overwrote displayed bank at us="+std::to_string(t/1000000)+" bank="+std::to_string(bank)+" field="+std::to_string(source_id));
            if(offset==0) { id[bank]=source_id;count[bank]=0;complete[bank]=false; }
            require(offset==count[bank],"capture address sequence");
            require(latched_data==pack(pattern(id[bank],offset%320,offset/320)),
                    "capture phase/field/RGB565 mismatch at "+std::to_string(offset));
            mem[latched_addr]=latched_data;count[bank]++;writes++;
            if(count[bank]==g_rows*320) { complete[bank]=true;newest_bank=bank;finished++; done_bank=bank; }
            write_end=t;
        }
        if(old_dir && !d.sram_dataDir) {
            require(!write_end || t-write_end>=6000,"write data hold <6ns");
            release_time=t;
        }
        old_we=d.sram_weN;old_dir=d.sram_dataDir;old_oe=d.sram_oeN;
        old_addr=d.sram_address;old_data=d.sram_dataOut;
    }
};

class Sim {
public:
    Vdc_gb_fb d;
    Sram ram;
    bool lcd,interlace;
    uint64_t time=0,next_c=3333,next_s=6666,next_d;
    uint64_t display_half;
    int acc=0,ph=0;
    int64_t pixel_count=0,field_start=0,field_pos=0;
    int source_id=0,expected_id=-1;
    uint64_t comparisons=0,edge_checks=0;
    int max_error=0;
    std::deque<Expected> pipe;
    bool vga=false;     // (GB-423) the VGA cable's 480p: a pixel enable at 27 MHz, 525 lines, the picture on the first lines
    Sim(bool l,bool il,bool v=false):lcd(l),interlace(il),vga(v),next_d(l?46297:18521),display_half(next_d) {
        d.clk=d.clk_sys=d.display_clk=0;
        d.rst=d.rst_sys=d.display_rst=1;d.running=1;
        d.vid_ce=d.vid_hs=d.vid_vs=d.vid_de=d.vid_rgb=d.vid_field=d.vid_il=0;
        d.x=d.y=1023;d.screen_w=l?480:720;d.screen_h=l?320:480;d.column_major=l;
        d.frame_start=0;d.sram_dataIn=0;
        d.eval();
        for(int i=0;i<32;i++) cycle(false);
        d.rst=d.rst_sys=d.display_rst=0;
    }
    void source() {
        if(d.rst) {d.vid_ce=0;return;}
        acc+=27;
        bool tick=acc>=150;
        if(tick) acc-=150;
        bool ce=tick && (ph || vga);
        if(tick) ph^=1;
        d.vid_ce=ce;
        if(!ce) return;
        const int len=vga?858*525:interlace?858*262+429:858*263;
        if(field_pos==len) {source_id++;field_start=pixel_count;field_pos=0;ram.field_end();}
        int h=int(pixel_count%858),line=int(pixel_count/858);
        int first=int((field_start+857)/858)+20;
        bool de=line>=first && line<first+g_rows && h>=150 && h<790;
        d.vid_hs=h<64;d.vid_vs=field_pos<858*3;d.vid_de=de;
        d.vid_field=interlace?(source_id&1):0;d.vid_il=interlace;
        if(de) {
            // Odd source columns are deliberately different, to catch phase.
            uint32_t p=pattern(source_id,(h-150)/2,line-first);
            d.vid_rgb=((h-150)&1)?(p^0xffffff):p;
        } else d.vid_rgb=0;
        field_pos++;pixel_count++;
    }
    void compare(const Expected& e) {
        int tolerance=e.exact?0:14;
        for(int shift: {0,8,16}) {
            int err=std::abs(int((d.rgb>>shift)&255)-int((e.rgb>>shift)&255));
            max_error=std::max(max_error,err);
            if(err>tolerance) throw std::runtime_error(
                std::string(lcd?"LCD":"HDMI")+(interlace?" 480i":" 240p")+
                " pixel ("+std::to_string(e.x)+","+std::to_string(e.y)+") field="+std::to_string(e.id)+
                " expected="+std::to_string(e.rgb)+" actual="+std::to_string(d.rgb)+
                " error="+std::to_string(err)+" time_us="+std::to_string(time/1000000));
        }
        comparisons++;
        if(e.x==0 || e.x==479 || e.x==719 || e.y==0 || e.y==319 || e.y==479 || e.x>=1000) edge_checks++;
    }
    // Advance independently clocked events to the next display rising edge.
    void cycle(bool check=true) {
        for(;;) {
            time=std::min({next_c,next_s,next_d});
            bool c=time==next_c,s=time==next_s,v=time==next_d;
            bool display_rise=v && !d.display_clk;
            if(c && d.clk) source(); // Inputs change at the source falling edge.
            d.sram_dataIn=ram.data(time,d);
            if(c) {d.clk=!d.clk;next_c+=3333;}
            if(s) {d.clk_sys=!d.clk_sys;next_s+=6666;}
            if(v) {d.display_clk=!d.display_clk;next_d+=display_half;}
            d.eval();
            if(!d.rst) ram.update(time,d,source_id);
            if(display_rise) {
                Expected e=reference(lcd,d.x,d.y,expected_id,check && expected_id>=0 && d.running);
                pipe.push_back(e);
                if(pipe.size()>=TEST_LATENCY) {
                    Expected due=pipe.front();pipe.pop_front();
                    if(check && !d.display_rst) compare(due);
                }
                return;
            }
        }
    }
    void blank(int cycles,bool check=true) {
        d.x=d.y=1023;
        for(int i=0;i<cycles;i++) cycle(check);
    }
    void until_us(uint64_t us) {while(time<us*1000000) blank(1,false);}
    void start() {
        require(ram.newest_bank>=0,"source has not completed a field");
        // Independent expected handover: the published bank, if one waits; else the one shown stays.
        if(ram.pending>=0) {ram.shown=ram.pending;ram.pending=-1;expected_id=ram.id[ram.shown];}
        ram.protect=ram.shown;
        d.frame_start=1;d.x=d.y=1023;cycle();d.frame_start=0;
        blank(lcd?1080:858);
    }
    void frame(bool pause) {
        start();
        const int major=lcd?480:480,minor=lcd?320:720;
        unsigned finished_before=ram.finished;
        for(int m=0;m<major;m++) {
            blank(lcd?40:138);
            if(pause && m==major/2) {
                uint64_t end=time+20000000000ULL;
                while(time<end) blank(1);
                require(ram.finished>finished_before,"no new field completed during scanout");
            }
            for(int n=0;n<minor;n++) {d.x=lcd?m:n;d.y=lcd?n:m;cycle();}
        }
        blank(TEST_LATENCY+8);
        require(!d.capture_overflow,"pending capture word overflow");
        require(!d.display_underflow,"cache deadline missed");
    }
    void run() {
        until_us(17100);
        frame(true);
        int old=expected_id;
        frame(false);
        require(expected_id!=old,"frame_start did not select completed field");
        // Repeated frame with no new publication; preserve bank, refill cache.
        frame(false);
        // Stop is synchronized to display; allow the synchronizer/pipeline.
        d.running=0;blank(TEST_LATENCY+8,false);
        expected_id=-1;
        for(int i=0;i<100;i++) {d.x=i*7%720;d.y=i*13%480;cycle();}
        blank(TEST_LATENCY+8);
        require(d.vblank_sys,"stopped core must report vblank");
        require(comparisons>uint64_t(lcd?480*320:720*480)*3,"insufficient coverage");
        require(ram.finished>=2,"double buffer not exercised");
        std::cout<<(lcd?"LCD":"HDMI")<<" "<<(interlace?"480i":"240p")
                 <<": pixels="<<comparisons<<" edge_checks="<<edge_checks
                 <<" max_channel_error="<<max_error<<" complete_fields="<<ram.finished
                 <<" source_fields="<<source_id<<" SRAM_writes="<<ram.writes<<" reads="<<ram.reads<<"\n";
    }
};
int main(int argc,char** argv) {
    Verilated::commandArgs(argc,argv);
    try {
        for(int rows:{240,239,224}) { g_rows=rows; std::cout<<"source lines "<<rows<<"\n";
            for(bool lcd:{false,true}) for(bool il:{false,true}) {Sim s(lcd,il);s.run();} }
        g_rows=239; std::cout<<"480p, source lines 239\n";
        for(bool lcd:{false,true}) {Sim s(lcd,false,true);s.run();}
        std::cout<<"PASS filter="<<TEST_FILTER<<" latency="<<TEST_LATENCY<<"\n";
        return 0;
    } catch(const std::exception& e) {std::cerr<<"FAIL: "<<e.what()<<"\n";return 1;}
}
