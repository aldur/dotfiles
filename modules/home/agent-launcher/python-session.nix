{
  pkgs,
  main,
  files ? { },
}:
let
  session = pkgs.linkFarm "agent-session" (
    {
      "__main__.py" = main;
      "login.py" = ./login.py;
    }
    // files
  );
in
[
  "${pkgs.python3}/bin/python3"
  "-I"
  (toString session)
]
