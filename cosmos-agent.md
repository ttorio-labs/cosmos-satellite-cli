# Guía del agente para preparar esta cuenta

Esta guía la abre la persona en Claude Code, en la cuenta donde trabajarán los agentes. El instalador de Hangar ya dejó
en esta cuenta `mise` (en `~/.local/bin`) y Claude Code. Lo que falta lo haces tú, con la persona delante, paso a paso, y
sin dar por hecho nada: la cuenta se llama como la persona la haya llamado, las carpetas están donde ella diga y nada
de esto exige `sudo`. Si un paso pide `sudo`, no lo hagas: dile a la persona que lo haga un administrador.

Las reglas de cada paso están escritas en `docs/clones.md` y `docs/machine-setup.md` del repositorio
`cosmos-conventions`: sigue esos documentos y no copies sus reglas aquí.

## Pasos

1. **Herramientas.** Comprueba que `mise --version` y `claude --version` responden. Si `mise` no está en el `PATH`,
   añade `~/.local/bin` al `PATH` de la cuenta. Cada repositorio instala sus herramientas con su `mise.toml`; no
   instales nada más para todos.
2. **Entrada en GitHub e identidad de Git.** Ayuda a la persona a entrar en GitHub con `gh auth login` y a fijar
   `user.name` y `user.email` de Git (el correo `noreply` de GitHub que ella elija).
3. **Carpetas.** Pregunta dónde quiere la persona sus repositorios y la carpeta de sesiones. No supongas rutas.
4. **Clonado con los vecinos.** Clona los repositorios que la persona nombre, cada uno junto a los demás, como dice
   `docs/clones.md`.
5. **Ajustes de respaldo.** Aplica los ajustes personales de Claude Code que `docs/machine-setup.md` pide para la
   cuenta, en los ajustes del usuario, no en el sistema.
6. **Remote Control.** Arranca Remote Control desde la carpeta de sesiones, como dice `docs/machine-setup.md`, para que
   la persona dirija a los agentes desde la app de Claude.

Al terminar, resume a la persona qué quedó hecho y qué no.
