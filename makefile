CFLAGS = -Wall -Wextra
LDFLAGS =
LDLIBS = -framework OpenGL -L/opt/homebrew/lib -lSDL2main -lSDL2 -Wl,-framework,Cocoa

APP = main
SRC = src
OBJ = obj
BIN = bin
APPLICATIONS_DIR ?= $(HOME)/Applications

CFLAGS += -I$(SRC)
SDL_LIBS = -L/opt/homebrew/lib -lSDL2

BIN_SRCS = $(wildcard $(SRC)/*.c)
LIB_SRCS = $(wildcard $(SRC)/*/*.c)
ALL_SRCS = $(BIN_SRCS) $(LIB_SRCS)

LIB_OBJS = $(LIB_SRCS:$(SRC)/%.c=$(OBJ)/%.o)
BIN_OBJS = $(BIN_SRCS:$(SRC)/%.c=$(OBJ)/%.o)
BINS     = $(BIN_SRCS:$(SRC)/%.c=$(BIN)/%)
MAC_APP_NAME = CM Player.app
MAC_APP  = $(BIN)/$(MAC_APP_NAME)
MAC_OBJ  = $(patsubst $(SRC)/%.m,$(OBJ)/%.o,$(wildcard $(SRC)/macos/*.m))
DEPS     = $(ALL_SRCS:$(SRC)/%.c=$(OBJ)/%.d) $(MAC_OBJ:.o=.d)

all: $(BINS) app

app: $(BIN)/CM\ Player.app/Contents/MacOS/cm-player

install: app
	mkdir -p "$(APPLICATIONS_DIR)"
	ditto "$(MAC_APP)" "$(APPLICATIONS_DIR)/$(MAC_APP_NAME)"

check: $(BIN)/gapless-check
	@fixture_dir=$$(mktemp -d "$${TMPDIR:-/tmp}/cm-gapless.XXXXXX") || exit 1; \
	trap 'rm -rf "$$fixture_dir"' EXIT; \
	"$(BIN)/gapless-check" "$$fixture_dir"

$(BIN)/gapless-check: tests/gapless.c $(SRC)/playback/playback.c $(SRC)/playback/playback.h $(OBJ)/miniaudio/miniaudio.o makefile
	@mkdir -p $(@D)
	$(CC) $(CFLAGS) $(LDFLAGS) $< $(OBJ)/miniaudio/miniaudio.o -o $@

$(BIN)/CM\ Player.app/Contents/MacOS/cm-player: $(MAC_OBJ) $(LIB_OBJS) \
      $(BIN)/CM\ Player.app/Contents/Info.plist \
      $(BIN)/CM\ Player.app/Contents/Resources/AppIcon.icns \
      $(BIN)/CM\ Player.app/Contents/Resources/AppIcon.svg makefile
	@mkdir -p "$(MAC_APP)/Contents/MacOS"
	$(CC) $(LDFLAGS) $(filter %.o,$^) $(SDL_LIBS) -framework Cocoa -framework QuartzCore -framework CoreText -framework ImageIO -framework MediaPlayer -framework AudioToolbox -framework AVFoundation -o "$@"
	codesign --force --sign - "$(MAC_APP)"

$(BIN)/CM\ Player.app/Contents/Info.plist: $(SRC)/macos/Info.plist
	@mkdir -p "$(MAC_APP)/Contents"
	cp "$<" "$@"

$(BIN)/CM\ Player.app/Contents/Resources/AppIcon.%: $(SRC)/macos/AppIcon.%
	@mkdir -p "$(MAC_APP)/Contents/Resources"
	cp "$<" "$@"

$(OBJ)/%.o: $(SRC)/%.m makefile
	@mkdir -p $(@D)
	$(CC) $(CFLAGS) -I/opt/homebrew/include -fobjc-arc -c $< -MMD -MP -o $@

$(BIN)/%: $(OBJ)/%.o $(LIB_OBJS)
	@mkdir -p $(@D)
	$(CC) $(LDFLAGS) $(filter %.o,$^) $(LDLIBS) -o $@

$(OBJ)/%.o: $(SRC)/%.c makefile
	@mkdir -p $(@D)
	$(CC) $(CFLAGS) $< -c -MMD -MP -o $@

compile_flags.txt: makefile
	@printf "%s\n" $(CFLAGS) > $@

run: all
	$(BIN)/$(APP)

watch:
	@while :; do \
		find $(SRC) makefile -type f | \
		entr -cd $(MAKE) run; [ $$? -eq 2 ] || break; \
		done

clean:
	@rm -rf $(BIN) $(OBJ)

-include $(DEPS)

.PHONY: all app install check build run watch clean
.SECONDARY: $(LIB_OBJS) $(BIN_OBJS)
.DELETE_ON_ERROR:
