2026-12-26T22:52:44.896313957Z #11 0.543 using ::fopen;
2026-12-26T22:52:44.896315174Z #11 0.543         ^
2026-12-26T22:52:44.896316518Z #11 0.543 In file included from src/settings.cpp:2:
2026-12-26T22:52:44.8963179Z #11 0.543 /opt/orbis/include/c++/v1/fstream:579:24: error: cannot initialize a parameter of type 'const char *' with an lvalue of type 'int'
2026-12-26T22:52:44.896319082Z #11 0.543       __file_ = fdopen(__fd, __mdstr);
2026-12-26T22:52:44.896320275Z #11 0.543                        ^~~~
2026-12-26T22:52:44.896321515Z #11 0.543 /opt/orbis/include/stdio.h:68:35: note: passing argument to parameter here
2026-12-26T22:52:44.896322667Z #11 0.543 FILE *fopen(const char *__restrict, const char *__restrict);
2026-12-26T22:52:44.896323913Z #11 0.543                                   ^
2026-12-26T22:52:44.896330471Z #11 0.548 fatal error: too many errors emitted, stopping now [-ferror-limit=]
2026-12-26T22:52:44.896331764Z #11 0.553 20 errors generated.
2026-12-26T22:52:44.896334208Z #11 0.557 make: *** [Makefile:15: src/settings.o] Error 1
2026-12-26T22:52:44.896335534Z #11 0.570 In file included from src/scanner.cpp:4:
2026-12-26T22:52:44.896336792Z #11 0.570 /opt/orbis/include/c++/v1/fstream:579:17: error: use of undeclared identifier 'fdopen'; did you mean 'fopen'?
2026-12-26T22:52:44.896338023Z #11 0.570       __file_ = fdopen(__fd, __mdstr);
2026-12-26T22:52:44.896339172Z #11 0.570                 ^
2026-12-26T22:52:44.896340324Z #11 0.570 /opt/orbis/include/c++/v1/cstdio:149:9: note: 'fopen' declared here
2026-12-26T22:52:44.896341514Z #11 0.570 using ::fopen;
2026-12-26T22:52:44.896342663Z #11 0.570         ^
2026-12-26T22:52:44.896343912Z #11 0.570 In file included from src/scanner.cpp:4:
2026-12-26T22:52:44.896345152Z #11 0.570 /opt/orbis/include/c++/v1/fstream:579:24: error: cannot initialize a parameter of type 'const char *' with an lvalue of type 'int'
2026-12-26T22:52:44.896346445Z #11 0.570       __file_ = fdopen(__fd, __mdstr);
2026-12-26T22:52:44.89634769Z #11 0.570                        ^~~~
2026-12-26T22:52:44.932177712Z #11 0.570 /opt/orbis/include/stdio.h:68:35: note: passing argument to parameter here
2026-12-26T22:52:44.932189Z #11 0.570 FILE *fopen(const char *__restrict, const char *__restrict);
2026-12-26T22:52:44.932190675Z #11 0.570                                   ^
2026-12-26T22:52:44.932192059Z #11 0.576 fatal error: too many errors emitted, stopping now [-ferror-limit=]
2026-12-26T22:52:44.932193945Z #11 0.588 20 errors generated.
2026-12-26T22:52:44.93219569Z #11 0.592 make: *** [Makefile:15: src/scanner.o] Error 1
2026-12-26T22:52:44.932197372Z #11 ERROR: process "/bin/sh -c cd /app/dz && make -j 2>&1 | tee /tmp/build.log; test -f /app/dz/darkzone.sprx" did not complete successfully: exit code: 1
2026-12-26T22:52:44.932198974Z ------
2026-12-26T22:52:44.93220033Z  > [6/6] RUN cd /app/dz && make -j 2>&1 | tee /tmp/build.log; test -f /app/dz/darkzone.sprx:
2026-12-26T22:52:44.932206067Z 0.570 In file included from src/scanner.cpp:4:
2026-12-26T22:52:44.932207896Z 0.570 /opt/orbis/include/c++/v1/fstream:579:24: error: cannot initialize a parameter of type 'const char *' with an lvalue of type 'int'
2026-12-26T22:52:44.93220918Z 0.570       __file_ = fdopen(__fd, __mdstr);
2026-12-26T22:52:44.932210528Z 0.570                        ^~~~
2026-12-26T22:52:44.932211833Z 0.570 /opt/orbis/include/stdio.h:68:35: note: passing argument to parameter here
2026-12-26T22:52:44.932213092Z 0.570 FILE *fopen(const char *__restrict, const char *__restrict);
2026-12-26T22:52:44.932214251Z 0.570                                   ^
2026-12-26T22:52:44.932223196Z 0.576 fatal error: too many errors emitted, stopping now [-ferror-limit=]
2026-12-26T22:52:44.932224542Z 0.588 20 errors generated.
2026-12-26T22:52:44.932225828Z 0.592 make: *** [Makefile:15: src/scanner.o] Error 1
2026-12-26T22:52:44.932227145Z ------
2026-12-26T22:52:44.93322602Z Dockerfile:719
2026-12-26T22:52:44.933237079Z --------------------
2026-12-26T22:52:44.933239773Z  717 |     PYEOF
2026-12-26T22:52:44.933242292Z  718 |     
2026-12-26T22:52:44.933245209Z  719 | >>> RUN cd /app/dz && make -j 2>&1 | tee /tmp/build.log; test -f /app/dz/darkzone.sprx
2026-12-26T22:52:44.933247839Z --------------------
2026-12-26T22:52:44.933249809Z error: failed to solve: process "/bin/sh -c cd /app/dz && make -j 2>&1 | tee /tmp/build.log; test -f /app/dz/darkzone.sprx" did not complete successfully: exit code: 1