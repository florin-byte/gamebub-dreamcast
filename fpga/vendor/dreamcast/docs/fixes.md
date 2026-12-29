# What the games taught us

Every entry here is a defect that showed up in a game on the console, with what the game did, what the cause
turned out to be and how it was repaired. They are kept because the symptom rarely points at the cause: a game
that leaves to the BIOS menu had a cache problem, a game with garbled text had an arithmetic problem.

"Confirmed" means the game was played on a rev2 console with the fix and the symptom was gone. Where a fix was
only checked in simulation, the entry says so.

The macro beside a title is the one that holds the change ([macros-gamebub.md](macros-gamebub.md)). A fix with no
macro is in the code unconditionally.

## The CPU

### Stale lines in the caches (`GB_XINV`)

*Quake III Arena left to the BIOS menu while loading. Mat Hoffman's Pro BMX stayed black after its loading
screen.*

The build uses caches eight times larger than the SH-4's, and an old line stays valid long after the chip would
have lost it. The BIOS reads some sectors without DMA and stores them through the uncached alias of the RAM; the
game then read the same addresses through the cache and got what was there before.

Now every write to the main RAM that goes around a cache invalidates that line. This is a rule for the whole
class, not for these two games: see [The caches](gamebub.md#the-caches). Confirmed with both games.

It was the hardest one to find, because a simulation that starts from a saved state starts with empty caches
and never has the old line.

### A register read twice (`GB_UBIRQ`)

*Toy Commander's textures came out shifted and the game stopped with its own error message.*

A load from an uncached address is replayed when its word arrives. If an interrupt was accepted in between, the
word was forgotten and the load read the address again after the handler. For RAM that is harmless. The GD-ROM's
data register gives the next word at every read, so one word of a sector was lost, about once a frame, in every
read without DMA. Confirmed.

### An interrupt on a handler's first instruction (`GB_IRQBL`)

*Hydro Thunder, ECW Hardcore Revolution and Samba de Amigo stopped in a loop.*

When an exception starts, SR.BL is set and blocks interrupts. Until the exception had started the CPU still decided
with the SR.BL of before; an interrupt accepted then overwrote the saved PC and status, and the handler returned to itself
for ever. Confirmed, together with the two fixes below.

### The word 0x0000 (`GB_NOP0`)

*Samba de Amigo did not get into the game.*

The game has 0x0000 in a delay slot. It is not a documented instruction; on the console's CPU it does nothing.
The core raised an illegal-instruction exception.

### Double precision (`GB_FPD`)

*Evil Dead - Hail to the King showed its text in wrong letters.*

The author's core did arithmetic with FPSCR.PR = 1 in single precision. Code compiled with GCC divides integers
through doubles, so integer divisions came out wrong. Double-precision add, subtract, multiply, divide and the
conversions now have a unit of their own, a serial one.

If a game shows broken text or broken logic only on this core, suspect arithmetic before graphics.

### Films ran slowly (`FP_DNT`)

*Sofdec films played far below their rate.*

The film decoder runs with FPSCR.DN = 0. In that mode a denormal operand must raise an exception, and the core
ran every FP instruction alone to be able to. Now each FP register carries a bit that says it may hold a
denormal, and only instructions that read such a register run alone. Films play to the end at a better rate; not
at the full one yet.

Two smaller things came out of the same work: `STS FPSCR` straight after `FSCHG` read the old size bit, and an
`FSCHG` that was replayed was executed twice (the car selection screen of Tokyo Xtreme Racer 2).

### Store queues with address translation (`SQ_TLB`)

*Ikaruga stayed black.*

The game sets MMUCR.AT and UTLB entries of 1 MB for the store-queue area only, and builds its display lists in
RAM through the store queues. Without translation the bursts went to the wrong megabyte and the tile accelerator
was sent zeroes. The core now translates store-queue addresses, and nothing else. Confirmed, together with the
End-Of-List fix below, which Ikaruga also needs.

## The tile accelerator and the renderer

### End-Of-List with no list open (`TA_BEOL`)

*Sega GT ran at a fraction of its speed.*

The game sends an End-Of-List for a list it never opened (an empty opaque list). The real chip ends the list the
word names and raises its interrupt. The core ignored it, and the game waited eleven fields for an interrupt
before every picture. Confirmed.

A game that is slow everywhere may be waiting for something, not short of CPU.

### Vertices far outside the screen (`GB_VEXP`)

*In Daytona USA the road was drawn over the car.*

The tile accelerator kept x and y in 16.4 fixed point, clamped at ±32768 pixels. Polygons near the camera have
vertices millions of pixels away; clamped, their edges went somewhere else. A vertex out of range now keeps its
value with an exponent, and the edge is set up from the end that is in range. Confirmed.

### Half size, decided in the wrong place (`GB_RS2`)

*Grand Theft Auto 2, Vanishing Point and Hydro Thunder showed the picture in a quarter of the screen.*

The core draws at half size and has to know, for each render, whether its scene was halved. It asked the clip
registers. GTA 2 clips to 638x478, Vanishing Point draws its menu in bands, and Hydro Thunder switches the
read-out off and on every field. The tile accelerator's own choice for the scene is now kept and looked up when
the render starts. Confirmed.

### Mipmaps with a 4-bit palette (`GB_MIP4`)

*Resident Evil - Code: Veronica's menu text was unreadable.* The offset of a mipmap level was computed wrongly
for this one texture format. Confirmed.

### A picture the game wrote itself

*Metropolis Street Racer's warning screen and Rayman 2's logos were shown enlarged, a quarter of them filling the
screen.*

A game can write a picture straight into the frame buffer, at 640x480. The read-out took it for a half-size
render. It now sees that the picture is not the renderer's and reads all of it. Confirmed.

### VGA mode

*Ikaruga, once past the black screen, was striped and enlarged.* The game chooses the 480-line non-interlaced
mode; the read-out handled only the interlaced one at half size. Confirmed.

## The GD-ROM

The firmware answers a sector request after a hundred milliseconds or so, and in that time the BIOS and the
games do things the first version of the interface did not expect.

### A read taken in several DMA transfers

*Metropolis Street Racer stayed black after its film was interrupted.* The game takes one long read in several
DMA transfers. The interface ended the read at the first. Confirmed.

### A read that is abandoned

*Tokyo Xtreme Racer 2 stopped when a race was about to start; Sonic Adventure when its film was interrupted.*

The BIOS drops a read in progress (the music's) and starts another. The sectors of the dropped read were still
arriving and were taken for the new one's. The interface now discards them. Also, the busy bit stays set while
sectors are awaited. Confirmed.

### DMA into the sound RAM (`GB_GDSND`)

*ECW Hardcore Revolution and Hydro Thunder stopped after loading.* They ask for a GD-ROM DMA straight into the
sound RAM. The interface wrote only to the main RAM. Confirmed.

### A game with a deadline

*Evil Dead - Hail to the King leaves to the BIOS menu when started from a CHD.* Not a defect of the core: the
game gives each file read eight seconds, and a CHD is read too slowly for its largest file. It runs from a
`.cue`. The README has the numbers.

If a game leaves to the BIOS menu, that is the game's own exit on an error. Look at the last disc read before
it.

## The board

### Saves did not reach the card

The firmware reads the memory card back through the core. The core answered after a fixed time, before the memory
had the data. It now waits for the memory. Confirmed.

### Green dots

*Small green dots in vertical lines, in some builds and not in others.* The cause was never proven. The registers
of the picture SRAM's pins were placed wherever the tools liked, so the read timing changed from build to build;
they are now constrained into the pins' own cells, and there have been no dots since.

### The date

The BIOS rejected its own saved date when the console's clock was behind it, and asked again at every start. The
flash is now written back to the card, and my firmware gives the core the local time.

## Not fixed

- **Windows CE games.** They need the MMU: translation of instruction and data addresses, TLB exceptions and
  `LDTLB`. Not started.
- **Film rate and film sound.** Films play below their rate and their sound stutters.
- **CHD read speed**, in the firmware.
- **Full speed.**
