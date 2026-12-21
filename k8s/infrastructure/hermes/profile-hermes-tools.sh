# Mounted at /etc/profile.d/zz-hermes-tools.sh. Debian's /etc/profile resets
# PATH for login shells (which the terminal tool uses), discarding the agent
# container's PATH. profile.d runs after that reset, so prepending the tool
# dir here keeps kubectl, flux, gh, jq, yq, sops, uv, dprint and gitleaks
# reachable. The image's own profile-hermes-path drop-in restores the
# /opt/hermes bins.
case ":${PATH}:" in
  *":/opt/data/bin:"*) ;;
  *) PATH="/opt/data/bin:${PATH}" ;;
esac
export PATH
