include $(top_srcdir)/build/modmake.rulesam
MODNAME=mod_agora

mod_LTLIBRARIES = mod_agora.la
mod_agora_la_SOURCES  = mod_agora.cpp 
mod_agora_la_CFLAGS   = $(AM_CFLAGS) -I.
mod_agora_la_LIBADD   = $(switch_builddir)/libfreeswitch.la
mod_agora_la_LDFLAGS  = -avoid-version -module -no-undefined -shared 

if HAVE_OPENAL
mod_agora_la_LDFLAGS += -lopenal -lm
mod_agora_la_CFLAGS += -DOPENAL_POSITIONING
endif


noinst_LTLIBRARIES = libmodagora.la

libmodagora_la_SOURCES  = $(mod_agora_la_SOURCES)
libmodagora_la_CFLAGS   = $(AM_CFLAGS) -I.
