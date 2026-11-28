#pragma once
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <cstdint>

struct Module {
    uint8_t* base = nullptr; size_t size = 0;
    uint8_t* text = nullptr; size_t textSize = 0;
    uint8_t* rdata = nullptr; size_t rdataSize = 0;
};
extern Module g_exe;

void Log(const char* fmt, ...);
uint8_t* FindPattern(const char* pattern, uint8_t* from = nullptr, uint8_t* to = nullptr, int nth = 0);
uint8_t* Rel32(uint8_t* insn, int dispOffset, int insnLen);
uint8_t* FunctionStart(const void* p);
bool InText(const void* p);
bool PatchPointer(void** where, void* value, void** oldOut);

// ui.cpp: the game's Slate UI drawn into both halves.
bool UI_Init(char* err, size_t errLen);
bool UI_Ready();
void UI_Set(bool on, double depth);
uint64_t UI_Paints();
