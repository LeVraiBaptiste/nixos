{ pkgs, ... }:
let
  whisperCuda = pkgs.whisper-cpp.override { cudaSupport = true; };

  modelsDir = "/etc/nixos/models";
  stateDir = "/var/lib/whisper-server";
  activeModelLink = "${stateDir}/model.bin";
  defaultModel = "${modelsDir}/ggml-large-v3-turbo.bin";

  llmPromptFile = pkgs.writeText "dictation-llm-prompt.txt" (
    builtins.readFile ../../scripts/dictation-llm-prompt.txt
  );

  dictateScript = pkgs.writeShellScriptBin "dictate" (builtins.readFile ../../scripts/dictate.sh);
  setupModelsScript = pkgs.writeShellScriptBin "setup-whisper-models" (
    builtins.readFile ../../scripts/setup-whisper-models.sh
  );
  speechToTextScript = pkgs.writeScriptBin "speech-to-text" ''
    #!${pkgs.python3}/bin/python3
    import os
    os.environ.setdefault("DICTATION_LLM_PROMPT", "${llmPromptFile}")
    ${builtins.readFile ../../scripts/speech-to-text.py}
  '';
  whisperClientScript = pkgs.writeScriptBin "whisper-client" ''
    #!${pkgs.python3}/bin/python3
    ${builtins.readFile ../../scripts/whisper-client.py}
  '';
  whisperModelScript = pkgs.writeShellScriptBin "whisper-model" (
    builtins.readFile ../../scripts/whisper-model.sh
  );
in
{
  environment.systemPackages = with pkgs; [
    whisperCuda
    ffmpeg
    wl-clipboard
    libnotify
    pulseaudio
    curl
    playerctl
    dictateScript
    setupModelsScript
    speechToTextScript
    whisperClientScript
    whisperModelScript
  ];

  programs.ydotool.enable = true;

  systemd.services.whisper-server = {
    description = "Whisper speech-to-text server";
    after = [ "network.target" ];
    wantedBy = [ "multi-user.target" ];

    path = [ pkgs.ffmpeg ];

    # [Unit] option: in serviceConfig systemd ignores it and the unit crash-loops
    # without a model. `whisper-model switch` restarts it once one is there.
    unitConfig.ConditionPathExists = activeModelLink;

    serviceConfig = {
      # All interfaces, but no firewall opening: reachable from outside through Nebula only
      # (workstation group, hosts/desktop)
      ExecStart = "${whisperCuda}/bin/whisper-server --model ${activeModelLink} --host 0.0.0.0 --port 8080 --convert -l fr --beam-size 5 --best-of 5";
      Restart = "on-failure";
      RestartSec = 5;
      SupplementaryGroups = [
        "video"
        "render"
      ];
    };
  };

  system.activationScripts.whisperModels = {
    text = ''
      mkdir -p ${modelsDir}
      chmod 755 ${modelsDir}
      mkdir -p ${stateDir}
      if [ ! -e ${activeModelLink} ]; then
        ln -sf ${defaultModel} ${activeModelLink}
      fi
    '';
  };
}
