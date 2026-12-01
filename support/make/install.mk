install: ## Install gem dependencies for current Gemfile 
	@echo "Installing gem dependencies"
	@bundle install

install-all: ## Install gem dependencies from all Gemfiles
	@echo "Installing gem dependencies"
	@git ls-files -z -- '*Gemfile*' ':!:*.lock' | xargs -0 -n1 bundle install --gemfile

update-all: ## Update gem dependencies in all Gemfiles
	@echo "Updating gem dependencies"
	@git ls-files -z -- '*Gemfile*' ':!:*.lock' | xargs -0 -n1 bundle update --all --gemfile
